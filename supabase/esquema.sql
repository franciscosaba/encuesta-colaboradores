-- =====================================================================
-- Encuestas de percepción y satisfacción de colaboradores · CBSJA
-- Esquema de base de datos para Supabase
--
-- Cómo usarlo: en Supabase abre «SQL Editor», pega TODO este archivo y
-- pulsa «Run». Se puede ejecutar más de una vez sin dañar datos.
--
-- Seguridad (resumen):
--  · La encuesta pública NO puede leer ni modificar tablas. Solo puede
--    llamar a tres funciones: consultar si la encuesta está abierta,
--    verificar un nombre y enviar sus respuestas.
--  · Solo los correos de la tabla «admins» que inicien sesión pueden
--    leer resultados, anular registros, cerrar o reabrir la encuesta y
--    guardar metas y ajustes.
--  · La bitácora no se puede editar ni borrar desde la aplicación.
--  · Una sola respuesta válida por nombre y versión (regla en la base).
-- =====================================================================

create extension if not exists fuzzystrmatch with schema extensions;
create extension if not exists unaccent with schema extensions;

-- ---------- Tablas ----------
create table if not exists public.admins (
  email  text primary key,
  creado timestamptz not null default now()
);

create table if not exists public.encuesta_estado (
  version_id        text primary key,
  recepcion_abierta boolean not null default true,
  cierre            jsonb,
  actualizado       timestamptz not null default now()
);

create sequence if not exists public.respuesta_seq;

create table if not exists public.respuestas (
  id          text primary key default ('R-' || lpad(nextval('public.respuesta_seq')::text, 4, '0')),
  version_id  text not null references public.encuesta_estado(version_id),
  nombre      text not null check (char_length(nombre) between 3 and 200),
  nombre_norm text not null,
  idem        text not null unique,
  respuestas  jsonb not null,
  fecha       timestamptz not null default now(),
  estado      text not null default 'Válida' check (estado in ('Válida','Anulada')),
  revision    text not null default '',
  similares   text[] not null default '{}',
  anulacion   jsonb
);
create unique index if not exists respuestas_una_valida
  on public.respuestas (version_id, nombre_norm) where estado = 'Válida';

create table if not exists public.bitacora (
  id          bigint generated always as identity primary key,
  fecha       timestamptz not null default now(),
  responsable text not null,
  accion      text not null,
  detalle     text
);

create table if not exists public.ajustes (
  clave           text primary key,
  valor           jsonb not null,
  actualizado     timestamptz not null default now(),
  actualizado_por text
);

-- ---------- Funciones de apoyo ----------
create or replace function public.es_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.admins
    where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;

create or replace function public.normalizar_nombre(t text) returns text
language sql stable set search_path = public, extensions as $$
  select trim(regexp_replace(
           regexp_replace(lower(extensions.unaccent(coalesce(t, ''))), '[^a-z\s]', ' ', 'g'),
           '\s+', ' ', 'g'));
$$;

-- Igual que en la aplicación: distancia de edición, palabras en común
-- y nombre contenido en el otro.
create or replace function public.similitud_nombres(a text, b text) returns numeric
language plpgsql stable set search_path = public, extensions as $$
declare
  r1 numeric; r2 numeric; ta text[]; tb text[]; inter int; contiene boolean;
begin
  if coalesce(a, '') = '' or coalesce(b, '') = '' then return 0; end if;
  r1 := 1 - extensions.levenshtein(left(a, 255), left(b, 255))::numeric / greatest(length(a), length(b));
  ta := array(select distinct x from unnest(string_to_array(a, ' ')) x);
  tb := array(select distinct x from unnest(string_to_array(b, ' ')) x);
  inter := (select count(*) from unnest(ta) x where x = any(tb));
  r2 := inter::numeric / greatest(cardinality(ta), cardinality(tb));
  contiene := (ta <@ tb) or (tb <@ ta);
  return greatest(r1, r2, case when contiene and inter >= 2 then 0.8 else 0 end);
end $$;

-- ---------- Funciones que usa la encuesta pública ----------
create or replace function public.estado_recepcion(p_version text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select recepcion_abierta from public.encuesta_estado where version_id = p_version), false);
$$;

create or replace function public.verificar_nombre(p_version text, p_nombre text) returns text
language plpgsql stable security definer set search_path = public as $$
declare n text := public.normalizar_nombre(p_nombre);
begin
  if not public.estado_recepcion(p_version) then return 'cerrada'; end if;
  if coalesce(cardinality(string_to_array(n, ' ')), 0) < 2 then return 'incompleto'; end if;
  if exists (select 1 from public.respuestas
             where version_id = p_version and estado = 'Válida' and nombre_norm = n) then
    return 'ya_respondio';
  end if;
  if exists (select 1 from public.respuestas
             where version_id = p_version and estado = 'Válida'
               and public.similitud_nombres(nombre_norm, n) >= 0.85) then
    return 'similar';
  end if;
  return 'ok';
end $$;

create or replace function public.enviar_respuesta(p_version text, p_nombre text, p_idem text, p_respuestas jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n text; previo text; sims text[]; nuevo text;
begin
  select id into previo from public.respuestas where idem = p_idem;
  if previo is not null then
    return jsonb_build_object('ok', true, 'id', previo, 'repetido', true);
  end if;
  if not public.estado_recepcion(p_version) then
    return jsonb_build_object('ok', false, 'error', 'cerrada');
  end if;
  n := public.normalizar_nombre(p_nombre);
  if coalesce(cardinality(string_to_array(n, ' ')), 0) < 2 then
    return jsonb_build_object('ok', false, 'error', 'incompleto');
  end if;
  if p_idem is null or char_length(p_idem) > 80
     or jsonb_typeof(p_respuestas) <> 'object' or pg_column_size(p_respuestas) > 200000 then
    return jsonb_build_object('ok', false, 'error', 'invalido');
  end if;
  if exists (select 1 from public.respuestas
             where version_id = p_version and estado = 'Válida' and nombre_norm = n) then
    return jsonb_build_object('ok', false, 'error', 'ya_respondio');
  end if;
  select coalesce(array_agg(id order by fecha), '{}') into sims
    from public.respuestas
   where version_id = p_version and estado = 'Válida'
     and public.similitud_nombres(nombre_norm, n) >= 0.85;
  begin
    insert into public.respuestas (version_id, nombre, nombre_norm, idem, respuestas, revision, similares)
    values (p_version, trim(regexp_replace(p_nombre, '\s+', ' ', 'g')), n, p_idem, p_respuestas,
            case when cardinality(sims) > 0 then 'Posible duplicado' else '' end, sims)
    returning id into nuevo;
  exception when unique_violation then
    return jsonb_build_object('ok', false, 'error', 'ya_respondio');
  end;
  insert into public.bitacora (responsable, accion, detalle)
  values ('Encuesta pública', 'Respuesta recibida',
          'Registro ' || nuevo || case when cardinality(sims) > 0 then ' (posible duplicado)' else '' end);
  return jsonb_build_object('ok', true, 'id', nuevo);
end $$;

create or replace function public.soy_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select public.es_admin();
$$;

-- ---------- Permisos ----------
alter table public.admins          enable row level security;
alter table public.encuesta_estado enable row level security;
alter table public.respuestas      enable row level security;
alter table public.bitacora        enable row level security;
alter table public.ajustes         enable row level security;

revoke all on public.admins, public.encuesta_estado, public.respuestas, public.bitacora, public.ajustes from anon, authenticated;
revoke all on sequence public.respuesta_seq from anon, authenticated;

grant select                 on public.admins          to authenticated;
grant select, update         on public.encuesta_estado to authenticated;
grant select, update         on public.respuestas      to authenticated;
grant select, insert         on public.bitacora        to authenticated;
grant select, insert, update on public.ajustes         to authenticated;

drop policy if exists admins_leen       on public.admins;
drop policy if exists estado_admin      on public.encuesta_estado;
drop policy if exists respuestas_leer   on public.respuestas;
drop policy if exists respuestas_editar on public.respuestas;
drop policy if exists bitacora_leer     on public.bitacora;
drop policy if exists bitacora_agregar  on public.bitacora;
drop policy if exists ajustes_admin     on public.ajustes;

create policy admins_leen       on public.admins          for select to authenticated using (public.es_admin());
create policy estado_admin      on public.encuesta_estado for all    to authenticated using (public.es_admin()) with check (public.es_admin());
create policy respuestas_leer   on public.respuestas      for select to authenticated using (public.es_admin());
create policy respuestas_editar on public.respuestas      for update to authenticated using (public.es_admin()) with check (public.es_admin());
create policy bitacora_leer     on public.bitacora        for select to authenticated using (public.es_admin());
create policy bitacora_agregar  on public.bitacora        for insert to authenticated with check (public.es_admin() and lower(responsable) = lower(auth.jwt() ->> 'email'));
create policy ajustes_admin     on public.ajustes         for all    to authenticated using (public.es_admin()) with check (public.es_admin());

-- Las funciones son ejecutables por todos por defecto: se restringen.
revoke execute on function public.es_admin(), public.soy_admin(), public.normalizar_nombre(text),
  public.similitud_nombres(text, text), public.estado_recepcion(text), public.verificar_nombre(text, text),
  public.enviar_respuesta(text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.estado_recepcion(text), public.verificar_nombre(text, text),
  public.enviar_respuesta(text, text, text, jsonb) to anon, authenticated;
grant execute on function public.soy_admin(), public.es_admin() to authenticated;

-- ---------- Datos iniciales ----------
insert into public.encuesta_estado (version_id, recepcion_abierta) values ('V2026', true)
  on conflict (version_id) do nothing;
insert into public.admins (email) values ('andrea.sierra@colsanjuandeavila.edu.co')
  on conflict (email) do nothing;
