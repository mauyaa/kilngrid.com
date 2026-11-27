-- Kilngrid database
-- Run once in Supabase: SQL Editor → New query → paste → Run.
-- Safe to run again; it only creates what is missing.

-- ─── Tables ───────────────────────────────────────────────────────────────
create table if not exists public.questions (
  id          uuid primary key default gen_random_uuid(),
  slug        text unique not null,
  title       text not null check (char_length(title) between 1 and 120),
  is_daily    boolean not null default false,
  created_at  timestamptz not null default now()
);

create table if not exists public.options (
  id           uuid primary key default gen_random_uuid(),
  question_id  uuid not null references public.questions(id) on delete cascade,
  position     smallint not null check (position between 0 and 3),
  label        text not null default '' check (char_length(label) <= 40),
  image_path   text check (image_path is null or char_length(image_path) <= 200),
  tone         smallint not null default 0 check (tone between 0 and 4),
  unique (question_id, position)
);

create table if not exists public.votes (
  question_id  uuid not null references public.questions(id) on delete cascade,
  option_id    uuid not null references public.options(id) on delete cascade,
  voter        text not null check (char_length(voter) between 8 and 64),
  created_at   timestamptz not null default now(),
  primary key (question_id, voter)
);
create index if not exists votes_option_idx on public.votes(option_id);

-- Row Level Security on, and no direct table access for the public key.
-- Everything goes through the functions below.
alter table public.questions enable row level security;
alter table public.options   enable row level security;
alter table public.votes     enable row level security;
revoke all on public.questions, public.options, public.votes from anon, authenticated;

-- ─── Functions ────────────────────────────────────────────────────────────

-- One question with its options and live counts.
create or replace function public.get_question(p_slug text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'slug', q.slug, 'title', q.title, 'created_at', q.created_at,
    'total', (select count(*) from votes v where v.question_id = q.id),
    'options', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', o.id, 'position', o.position, 'label', o.label, 'image_path', o.image_path, 'tone', o.tone,
        'votes', (select count(*) from votes v where v.option_id = o.id)
      ) order by o.position) from options o where o.question_id = q.id), '[]'::jsonb)
  )
  from questions q where q.slug = p_slug;
$$;

-- Create a question with 2–4 options. Returns the new slug.
create or replace function public.create_question(p_title text, p_options jsonb)
returns text language plpgsql volatile security definer set search_path = public as $$
declare
  v_slug text; v_qid uuid; v_opt jsonb; v_pos int := 0; v_n int;
begin
  p_title := btrim(coalesce(p_title, ''));
  if char_length(p_title) < 1 or char_length(p_title) > 120 then raise exception 'title_invalid'; end if;
  v_n := jsonb_array_length(coalesce(p_options, '[]'::jsonb));
  if v_n < 2 or v_n > 4 then raise exception 'options_invalid'; end if;

  loop
    v_slug := substr(md5(gen_random_uuid()::text || clock_timestamp()::text), 1, 8);
    exit when not exists (select 1 from questions where slug = v_slug);
  end loop;

  insert into questions(slug, title) values (v_slug, p_title) returning id into v_qid;
  for v_opt in select * from jsonb_array_elements(p_options) loop
    if coalesce(btrim(v_opt->>'label'), '') = '' and coalesce(v_opt->>'image_path', '') = '' then
      raise exception 'option_empty';
    end if;
    insert into options(question_id, position, label, image_path, tone)
    values (v_qid, v_pos, left(btrim(coalesce(v_opt->>'label', '')), 40),
            nullif(left(coalesce(v_opt->>'image_path', ''), 200), ''),
            least(greatest(coalesce((v_opt->>'tone')::int, 0), 0), 4));
    v_pos := v_pos + 1;
  end loop;
  return v_slug;
end $$;

-- Cast (or change) this device's vote. Returns the fresh question with counts.
create or replace function public.cast_vote(p_slug text, p_option uuid, p_voter text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v_qid uuid;
begin
  select id into v_qid from questions where slug = p_slug;
  if v_qid is null then raise exception 'not_found'; end if;
  if not exists (select 1 from options where id = p_option and question_id = v_qid) then raise exception 'option_invalid'; end if;
  if char_length(coalesce(p_voter, '')) < 8 or char_length(p_voter) > 64 then raise exception 'voter_invalid'; end if;
  insert into votes(question_id, option_id, voter) values (v_qid, p_option, p_voter)
  on conflict (question_id, voter) do update set option_id = excluded.option_id, created_at = now();
  return get_question(p_slug);
end $$;

-- The current question of the day.
create or replace function public.get_daily()
returns jsonb language sql stable security definer set search_path = public as $$
  select get_question(slug) from questions where is_daily order by created_at desc limit 1;
$$;

revoke all on function public.get_question(text), public.create_question(text, jsonb),
  public.cast_vote(text, uuid, text), public.get_daily() from public;
grant execute on function public.get_question(text), public.create_question(text, jsonb),
  public.cast_vote(text, uuid, text), public.get_daily() to anon, authenticated;

-- ─── Photo storage ────────────────────────────────────────────────────────
-- Public bucket for option images: 5 MB max, images only.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('options', 'options', true, 5242880, array['image/jpeg','image/png','image/webp','image/gif'])
on conflict (id) do update set public = true, file_size_limit = 5242880,
  allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif'];

drop policy if exists "anyone can upload option images" on storage.objects;
create policy "anyone can upload option images" on storage.objects
  for insert to anon, authenticated with check (bucket_id = 'options');

-- ─── Question of the day (seed) ───────────────────────────────────────────
do $$
declare v_qid uuid;
begin
  if not exists (select 1 from questions where slug = 'less-is-more') then
    insert into questions(slug, title, is_daily) values ('less-is-more', 'Less is more?', true) returning id into v_qid;
    insert into options(question_id, position, label) values (v_qid, 0, 'Yes'), (v_qid, 1, 'No');
  end if;
end $$;
