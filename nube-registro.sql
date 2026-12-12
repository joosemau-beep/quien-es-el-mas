-- ¿Quién es el más…? Parte 3: los que juegan se registran desde su celular (nombre + foto opcional)
-- y con esos registrados se juega. Va encima de nube.sql y nube-fotos.sql (ya aplicados).
-- Reemplaza la lista que publicaba la tele (quien_lista) y la tabla de fotos (quien_fotos), que quedan vacías y se borran.
-- Reglas:
--  * Cada celular se registra con su propio token al azar ("dueño"), distinto del token con el que vota:
--    en la base no hay forma de ligar un registro (nombre o foto) con un voto.
--  * Un celular = un registro. Puede cambiar su nombre o su foto; nadie más puede tocarlos (salvo la tele con su llave).
--  * Nombres únicos sin importar mayúsculas; máximo 60 registrados.
--  * Cualquiera ve los nombres registrados (son la lista del juego); las fotos solo la tele, con su llave.
--  * Los registros duran 2 días desde su último cambio; la tele tiene "Borrar el registro" para dejarlo limpio al terminar.
--  * El registro desde el celular solo está abierto mientras hay fiesta: 6 horas desde que la tele abrió con su llave
--    (se renueva con cada pregunta). Fuera de eso, nadie de internet puede llenar la lista.
--  * Los nombres se limpian: sin caracteres invisibles ni de dirección, espacios raros a un espacio, forma Unicode NFC.

begin;

drop function if exists public.quien_publicar(text, jsonb);
drop function if exists public.quien_subir(text, text, text);
drop function if exists public.quien_soltar(text);
drop function if exists public.quien_fotos(text);
drop function if exists public.quien_foto(text, text);
drop function if exists public.quien_quitar(text, text);
drop function if exists public.quien_borrar_fotos(text);
drop table if exists public.quien_fotos;
drop table if exists public.quien_lista;

alter table public.quien_anfitrion add column if not exists registro_hasta timestamptz;

create table public.quien_jugadores (
  dueno text primary key check (char_length(dueno) between 16 and 64),
  nombre text not null check (char_length(nombre) between 1 and 40 and nombre = btrim(nombre) and nombre !~ '[[:cntrl:]]'
    and nombre !~ '[\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]'
    and nombre !~ '[\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180f\u200b\u200c\u200e\u200f\u202a-\u202e\u2060-\u206f\u2800\u3164\uffa0\ufeff\ufff9-\ufffb]'),
  foto text check (foto is null or (char_length(foto) <= 150000 and foto ~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+={0,2}$')),
  creado timestamptz not null default now(),
  cambiado timestamptz not null default now()
);
create unique index quien_jugadores_nombre on public.quien_jugadores (lower(nombre));
alter table public.quien_jugadores enable row level security;
revoke all on public.quien_jugadores from anon, authenticated;

-- Alta o cambio de nombre (la usan el celular y la tele; no se expone).
create function public.quien_alta(p_dueno text, p_nombre text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare n text;
begin
  if p_dueno is null or char_length(p_dueno) not between 16 and 64 then raise exception 'token'; end if;
  if char_length(p_nombre) > 400 then raise exception 'nombre'; end if;
  n := normalize(coalesce(p_nombre, ''), NFC);
  -- fuera lo invisible y lo que voltea el texto ("Ana" y "Ana" + espacio de ancho cero serían dos botones iguales)
  n := regexp_replace(n, '[\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180f\u200b\u200c\u200e\u200f\u202a-\u202e\u2060-\u206f\u2800\u3164\uffa0\ufeff\ufff9-\ufffb]', '', 'g');
  -- unión de emojis y selectores de variante: solo se quedan pegados a un emoji o símbolo
  n := regexp_replace(n, '(?<![\u2190-\u2bff\U0001f000-\U0001faff])[\u200d\ufe00-\ufe0f]', '', 'g');
  n := btrim(regexp_replace(n, '[\s\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+', ' ', 'g'));
  if char_length(n) not between 1 and 40 or n ~ '[[:cntrl:]]' then raise exception 'nombre'; end if;
  perform pg_advisory_xact_lock(hashtext('public.quien_jugadores')); -- registros en fila: el tope de 60 no se pasa
  delete from quien_jugadores where cambiado < now() - interval '2 days';
  if exists (select 1 from quien_jugadores where lower(nombre) = lower(n) and dueno <> p_dueno) then raise exception 'ocupado'; end if;
  if not exists (select 1 from quien_jugadores where dueno = p_dueno) and (select count(*) from quien_jugadores) >= 60 then raise exception 'lleno'; end if;
  insert into quien_jugadores (dueno, nombre) values (p_dueno, n)
  on conflict (dueno) do update set nombre = excluded.nombre, cambiado = now();
  return n;
end $$;
revoke execute on function public.quien_alta(text, text) from public, anon, authenticated;

-- ---------- celular ----------
-- Registrarse (o cambiar de nombre). Devuelve el nombre ya limpio. Solo con la fiesta en curso.
create function public.quien_registrar(p_dueno text, p_nombre text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where registro_hasta > now()) then raise exception 'cerrado'; end if;
  return quien_alta(p_dueno, p_nombre);
end $$;

-- Subir (o cambiar) la foto del propio registro.
create function public.quien_subir(p_dueno text, p_foto text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if p_foto is null or char_length(p_foto) > 150000 or p_foto !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+={0,2}$' then raise exception 'foto'; end if;
  update quien_jugadores set foto = p_foto, cambiado = now() where dueno = p_dueno and cambiado > now() - interval '2 days';
  if not found then raise exception 'registro'; end if;
end $$;

-- Quitar la propia foto (sigue registrado).
create function public.quien_soltar(p_dueno text) returns void
language sql security definer set search_path = public, pg_temp as $$
  update quien_jugadores set foto = null, cambiado = now() where dueno = p_dueno;
$$;

-- ver: igual que antes; la lista ahora son los registrados (en orden de llegada). Nunca trae fotos ni dueños.
create or replace function public.quien_ver() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare r quien_ronda; l jsonb;
begin
  select jsonb_agg(nombre order by creado, nombre) into l from quien_jugadores where cambiado > now() - interval '2 days';
  select * into r from quien_ronda order by creada desc limit 1;
  if not found or r.creada < now() - interval '3 hours' then return jsonb_build_object('ronda', null, 'lista', l); end if;
  return jsonb_build_object(
    'ronda', r.id, 'num', r.num, 'total', r.total, 'categoria', r.categoria, 'nombres', r.nombres, 'abierta', r.abierta, 'lista', l,
    'votos', (select count(*) from quien_votos where ronda = r.id),
    'resultado', case when r.abierta then null else coalesce(
      (select jsonb_object_agg(nombre, n) from (select nombre, count(*) n from quien_votos where ronda = r.id group by nombre) x),
      '{}'::jsonb) end);
end $$;

-- ---------- tele (con llave) ----------
-- revisar la llave al abrir la tele: además abre el registro de los celulares por 6 horas
create or replace function public.quien_llave(p_clave text) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update quien_anfitrion set registro_hasta = now() + interval '6 hours' where clave = p_clave;
  return found;
end $$;

-- abrir: como en nube.sql (ya no publica lista: la lista son los registrados).
create or replace function public.quien_abrir(p_clave text, p_categoria text, p_nombres jsonb, p_num int, p_total int) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare limpios jsonb; nuevo uuid;
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  perform pg_advisory_xact_lock(hashtext('public.quien_abrir')); -- dos aperturas a la vez: una espera a la otra
  limpios := quien_limpiar(p_nombres);
  update quien_anfitrion set registro_hasta = now() + interval '6 hours' where clave = p_clave; -- fiesta larga: sigue abierto
  update quien_ronda set abierta = false where abierta;
  delete from quien_ronda where creada < now() - interval '2 days';
  delete from quien_jugadores where cambiado < now() - interval '2 days'; -- las selfies viejas no se quedan
  insert into quien_ronda (creada, categoria, nombres, num, total) values (clock_timestamp(), btrim(p_categoria), limpios, p_num, p_total) returning id into nuevo;
  return nuevo;
end $$;

-- Agregar a alguien que no tiene celular.
create function public.quien_agregar(p_clave text, p_nombre text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  return quien_alta('tele-' || md5(random()::text || clock_timestamp()::text), p_nombre);
end $$;

-- Quién tiene foto (nombre -> cuándo cambió), una foto, quitar a alguien del juego y borrar todo el registro.
create function public.quien_fotos(p_clave text) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  return coalesce((select jsonb_object_agg(nombre, extract(epoch from cambiado)) from quien_jugadores
                   where foto is not null and cambiado > now() - interval '2 days'), '{}'::jsonb);
end $$;

create function public.quien_foto(p_clave text, p_nombre text) returns text
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  return (select foto from quien_jugadores where nombre = p_nombre and cambiado > now() - interval '2 days');
end $$;

create function public.quien_quitar(p_clave text, p_nombre text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  delete from quien_jugadores where nombre = p_nombre;
end $$;

create function public.quien_borrar_registro(p_clave text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from quien_anfitrion where clave = p_clave) then raise exception 'llave'; end if;
  delete from quien_jugadores where true;
end $$;

revoke execute on function public.quien_registrar(text, text), public.quien_subir(text, text), public.quien_soltar(text),
  public.quien_agregar(text, text), public.quien_fotos(text), public.quien_foto(text, text), public.quien_quitar(text, text),
  public.quien_borrar_registro(text) from public, anon, authenticated;
grant execute on function public.quien_registrar(text, text), public.quien_subir(text, text), public.quien_soltar(text),
  public.quien_agregar(text, text), public.quien_fotos(text), public.quien_foto(text, text), public.quien_quitar(text, text),
  public.quien_borrar_registro(text) to anon;

commit;
notify pgrst, 'reload schema';
