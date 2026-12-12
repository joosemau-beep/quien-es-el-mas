-- ¿Quién es el más…? Parte 2: cada quien elige su nombre y sube una foto para el podio del top 3.
-- Va encima de nube.sql (ya aplicado).
-- Reglas:
--  * La foto se guarda con su propio token al azar ("dueño"), distinto del token con el que se vota:
--    en la base no hay forma de ligar una foto (o un nombre) con un voto.
--  * Solo la tele (con su llave) puede ver las fotos. Cada celular tiene a lo más una foto,
--    y solo ese celular la puede cambiar. La tele puede quitar cualquiera.
--  * Las fotos dejan de verse a los 2 días y se borran del todo la siguiente vez que alguien juega;
--    la tele además tiene "Borrar todas las fotos" para dejarlo limpio al terminar la posada.
--  * La lista de nombres solo se ve 12 horas después de que la tele la publica (la tele la vuelve a publicar al abrirse).

-- La lista de nombres que publica la tele (para que el celular pregunte "¿Quién eres?" antes de empezar).
create table public.quien_lista (
  id int primary key default 1 check (id = 1),
  nombres jsonb not null check (jsonb_typeof(nombres) = 'array' and jsonb_array_length(nombres) between 2 and 60),
  cambiada timestamptz not null default now()
);

create table public.quien_fotos (
  nombre text primary key check (char_length(nombre) between 1 and 40),
  dueno text not null unique check (char_length(dueno) between 16 and 64),
  foto text not null check (char_length(foto) <= 150000 and foto ~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+={0,2}$'),
  subida timestamptz not null default now()
);

alter table public.quien_lista enable row level security;
alter table public.quien_fotos enable row level security;
revoke all on public.quien_lista, public.quien_fotos from anon, authenticated;

-- Limpia y valida una lista de nombres (la usan abrir y publicar; no se expone).
create function public.quien_limpiar(p_nombres jsonb) returns jsonb
language plpgsql immutable set search_path = public, pg_temp as $$
declare limpios jsonb;
begin
  if p_nombres is null or jsonb_typeof(p_nombres) <> 'array' then raise exception 'nombres'; end if;
  if exists (select 1 from jsonb_array_elements(p_nombres) e
             where jsonb_typeof(e) <> 'string' or char_length(btrim(e #>> '{}')) not between 1 and 40) then raise exception 'nombres'; end if;
  select jsonb_agg(btrim(e #>> '{}') order by i) into limpios from jsonb_array_elements(p_nombres) with ordinality t (e, i);
  if jsonb_array_length(coalesce(limpios, '[]')) not between 2 and 60 then raise exception 'nombres'; end if;
  if (select count(distinct lower(x #>> '{}')) from jsonb_array_elements(limpios) x) <> jsonb_array_length(limpios) then raise exception 'repetidos'; end if;
  return limpios;
end $$;
revoke execute on function public.quien_limpiar(jsonb) from public, anon, authenticated;

-- La tele publica la lista de nombres (al preparar y al abrir cada pregunta).
create function public.quien_publicar(p_clave text, p_nombres jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  insert into quien_lista (id, nombres, cambiada) values (1, quien_limpiar(p_nombres), now())
  on conflict (id) do update set nombres = excluded.nombres, cambiada = excluded.cambiada;
  delete from quien_fotos where subida < now() - interval '2 days';
end $$;

-- abrir: igual que antes, y además deja publicada la lista.
create or replace function public.quien_abrir(p_clave text, p_categoria text, p_nombres jsonb, p_num int, p_total int) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare limpios jsonb; nuevo uuid;
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  perform pg_advisory_xact_lock(hashtext('public.quien_abrir')); -- dos aperturas a la vez: una espera a la otra
  limpios := quien_limpiar(p_nombres);
  update quien_ronda set abierta = false where abierta;
  delete from quien_ronda where creada < now() - interval '2 days';
  insert into quien_ronda (creada, categoria, nombres, num, total) values (clock_timestamp(), btrim(p_categoria), limpios, p_num, p_total) returning id into nuevo;
  insert into quien_lista (id, nombres, cambiada) values (1, limpios, now())
  on conflict (id) do update set nombres = excluded.nombres, cambiada = excluded.cambiada;
  delete from quien_fotos where subida < now() - interval '2 days';
  return nuevo;
end $$;

-- ver: igual que antes, y además trae la lista publicada (para "¿Quién eres?").
create or replace function public.quien_ver() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare r quien_ronda; l jsonb;
begin
  select nombres into l from quien_lista where id = 1 and cambiada > now() - interval '12 hours';
  select * into r from quien_ronda order by creada desc limit 1;
  if not found or r.creada < now() - interval '3 hours' then return jsonb_build_object('ronda', null, 'lista', l); end if;
  return jsonb_build_object(
    'ronda', r.id, 'num', r.num, 'total', r.total, 'categoria', r.categoria, 'nombres', r.nombres, 'abierta', r.abierta, 'lista', l,
    'votos', (select count(*) from quien_votos where ronda = r.id),
    'resultado', case when r.abierta then null else coalesce(
      (select jsonb_object_agg(nombre, n) from (select nombre, count(*) n from quien_votos where ronda = r.id group by nombre) x),
      '{}'::jsonb) end);
end $$;

-- El celular sube (o cambia) su foto. Un celular = una foto: si antes eligió otro nombre, esa se borra.
create function public.quien_subir(p_nombre text, p_dueno text, p_foto text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare l jsonb; n int;
begin
  select nombres into l from quien_lista where id = 1 and cambiada > now() - interval '12 hours';
  if l is null or p_nombre is null or not (l ? p_nombre) then raise exception 'nombre'; end if;
  if p_dueno is null or char_length(p_dueno) not between 16 and 64 then raise exception 'token'; end if;
  if p_foto is null or char_length(p_foto) > 150000 or p_foto !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+={0,2}$' then raise exception 'foto'; end if;
  delete from quien_fotos where subida < now() - interval '2 days';
  delete from quien_fotos where dueno = p_dueno and nombre <> p_nombre;
  insert into quien_fotos (nombre, dueno, foto) values (p_nombre, p_dueno, p_foto)
  on conflict (nombre) do update set foto = excluded.foto, subida = now() where quien_fotos.dueno = excluded.dueno;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'ocupado'; end if; -- ese nombre ya tiene foto desde otro celular
end $$;

-- El celular quita su propia foto.
create function public.quien_soltar(p_dueno text) returns void
language sql security definer set search_path = public, pg_temp as $$
  delete from quien_fotos where dueno = p_dueno;
$$;

-- La tele: quién tiene foto (nombre -> cuándo se subió), una foto, y quitar una foto.
create function public.quien_fotos(p_clave text) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  return coalesce((select jsonb_object_agg(nombre, extract(epoch from subida)) from quien_fotos where subida > now() - interval '2 days'), '{}'::jsonb);
end $$;

create function public.quien_foto(p_clave text, p_nombre text) returns text
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  return (select foto from quien_fotos where nombre = p_nombre and subida > now() - interval '2 days');
end $$;

create function public.quien_quitar(p_clave text, p_nombre text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  delete from quien_fotos where nombre = p_nombre;
end $$;

-- Al terminar la posada: borra todas las fotos y la lista publicada.
create function public.quien_borrar_fotos(p_clave text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  delete from quien_fotos where true;
  delete from quien_lista where true;
end $$;

revoke execute on function public.quien_publicar(text, jsonb), public.quien_subir(text, text, text), public.quien_soltar(text),
  public.quien_fotos(text), public.quien_foto(text, text), public.quien_quitar(text, text), public.quien_borrar_fotos(text) from public, anon, authenticated;
grant execute on function public.quien_publicar(text, jsonb), public.quien_subir(text, text, text), public.quien_soltar(text),
  public.quien_fotos(text), public.quien_foto(text, text), public.quien_quitar(text, text), public.quien_borrar_fotos(text) to anon;
notify pgrst, 'reload schema';
