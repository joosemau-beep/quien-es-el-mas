-- ¿Quién es el más…? Votos en vivo desde el celular, resultados en la tele.
-- Mismo candado que el Jeopardy: tablas cerradas (RLS + revoke) y solo se entra por funciones.
-- La tele (anfitrión) abre y cierra cada pregunta con su llave secreta (va en su link, tele.html#k=...).
-- Los votos son anónimos: se guarda un token al azar del celular y el nombre votado, nunca quién votó.
-- Mientras la pregunta está abierta solo se ve cuántos votaron; el reparto sale hasta que la tele la cierra.
-- Una ronda de hace más de 3 horas ya no cuenta (así un ensayo de días antes no aparece en la posada).

create table public.quien_anfitrion (
  clave text primary key check (char_length(clave) >= 20)
);

create table public.quien_ronda (
  id uuid primary key default gen_random_uuid(),
  creada timestamptz not null default now(),
  categoria text not null check (char_length(categoria) between 1 and 200),
  nombres jsonb not null check (jsonb_typeof(nombres) = 'array' and jsonb_array_length(nombres) between 2 and 60),
  num int not null check (num between 1 and 200),
  total int not null check (total between num and 200),
  abierta boolean not null default true
);
create index quien_ronda_creada on public.quien_ronda (creada desc);

create table public.quien_votos (
  ronda uuid not null references public.quien_ronda (id) on delete cascade,
  token text not null check (char_length(token) between 16 and 64),
  nombre text not null check (char_length(nombre) between 1 and 40),
  primary key (ronda, token)
);

alter table public.quien_anfitrion enable row level security;
alter table public.quien_ronda enable row level security;
alter table public.quien_votos enable row level security;
revoke all on public.quien_anfitrion, public.quien_ronda, public.quien_votos from anon, authenticated;

-- Lo que ven la tele y los celulares: la pregunta actual (la más nueva).
create function public.quien_ver() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare r quien_ronda;
begin
  select * into r from quien_ronda order by creada desc limit 1;
  if not found or r.creada < now() - interval '3 hours' then return jsonb_build_object('ronda', null); end if;
  return jsonb_build_object(
    'ronda', r.id, 'num', r.num, 'total', r.total, 'categoria', r.categoria, 'nombres', r.nombres, 'abierta', r.abierta,
    'votos', (select count(*) from quien_votos where ronda = r.id),
    'resultado', case when r.abierta then null else coalesce(
      (select jsonb_object_agg(nombre, n) from (select nombre, count(*) n from quien_votos where ronda = r.id group by nombre) x),
      '{}'::jsonb) end);
end $$;

-- Votar (o cambiar el voto) mientras la pregunta actual siga abierta.
create function public.quien_votar(p_ronda uuid, p_token text, p_nombre text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r quien_ronda;
begin
  -- for update: los votos de la misma ronda van en fila (el tope no se pasa) y cerrar espera al voto en camino
  select * into r from quien_ronda order by creada desc limit 1 for update;
  if not found or r.id is distinct from p_ronda or not r.abierta or r.creada < now() - interval '3 hours' then raise exception 'cerrada'; end if;
  if p_nombre is null or not (r.nombres ? p_nombre) then raise exception 'nombre'; end if;
  if p_token is null or char_length(p_token) not between 16 and 64 then raise exception 'token'; end if;
  -- ponytail: tope fijo contra spam con scripts; un celular honesto vota una vez por pregunta.
  if (select count(*) from quien_votos where ronda = r.id) >= 150
     and not exists (select 1 from quien_votos where ronda = r.id and token = p_token) then raise exception 'lleno'; end if;
  insert into quien_votos (ronda, token, nombre) values (r.id, p_token, p_nombre)
  on conflict (ronda, token) do update set nombre = excluded.nombre;
end $$;

-- La tele revisa su llave al abrir.
create function public.quien_llave(p_clave text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from quien_anfitrion where clave = p_clave);
$$;

-- La tele abre una pregunta nueva (cierra la anterior). Devuelve el id de la ronda.
create function public.quien_abrir(p_clave text, p_categoria text, p_nombres jsonb, p_num int, p_total int) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare limpios jsonb; nuevo uuid;
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  perform pg_advisory_xact_lock(hashtext('public.quien_abrir')); -- dos aperturas a la vez: una espera a la otra
  if p_nombres is null or jsonb_typeof(p_nombres) <> 'array' then raise exception 'nombres'; end if;
  if exists (select 1 from jsonb_array_elements(p_nombres) e
             where jsonb_typeof(e) <> 'string' or char_length(btrim(e #>> '{}')) not between 1 and 40) then raise exception 'nombres'; end if;
  select jsonb_agg(btrim(e #>> '{}') order by i) into limpios from jsonb_array_elements(p_nombres) with ordinality t (e, i);
  if (select count(distinct lower(x #>> '{}')) from jsonb_array_elements(limpios) x) <> jsonb_array_length(limpios) then raise exception 'repetidos'; end if;
  update quien_ronda set abierta = false where abierta;
  delete from quien_ronda where creada < now() - interval '2 days';
  insert into quien_ronda (creada, categoria, nombres, num, total) values (clock_timestamp(), btrim(p_categoria), limpios, p_num, p_total) returning id into nuevo;
  return nuevo;
end $$;

-- La tele cierra la votación (los celulares ya no pueden votar y sale el resultado).
create function public.quien_cerrar(p_clave text, p_ronda uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  update quien_ronda set abierta = false where id = p_ronda;
end $$;

revoke execute on function public.quien_ver(), public.quien_votar(uuid, text, text), public.quien_llave(text),
  public.quien_abrir(text, text, jsonb, int, int), public.quien_cerrar(text, uuid) from public, anon, authenticated;
grant execute on function public.quien_ver(), public.quien_votar(uuid, text, text), public.quien_llave(text),
  public.quien_abrir(text, text, jsonb, int, int), public.quien_cerrar(text, uuid) to anon;
notify pgrst, 'reload schema';
