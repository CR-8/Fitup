-- Everything this Supabase project is missing, as of 2026-10-24: migrations
-- 0005, 0006, 0008, 0009, 0012 and 0013, verbatim and in order, in one
-- transaction (all or nothing). Each is safe to run again. Paste the whole
-- file into the Supabase SQL editor and run it once.

begin;

-- ============================================================
-- 0005_exercise_vectors.sql
-- ============================================================

-- Retrieval for Syn: a vector space over the catalogue, and the medical/dietary
-- guidance Syn is trusted to repeat when a condition is declared.
--
-- Both tables are populated and queried from `supabase/functions/syn`, the
-- Edge Function that embeds a user's situation with `gte-small` and asks
-- `match_exercises` for the catalogue rows and guidance passages that actually
-- apply to it. Nothing here runs on the device: pgvector only exists inside
-- Postgres, and `gte-small` only runs inside the Edge runtime that Deno
-- function is written for.
--
-- Everything here is additive. `src/crud/ai/index.ts` still builds a plain,
-- unranked candidate list from the local SQLite catalogue when no retrieval
-- endpoint is configured, exactly as it did before this migration -- so a
-- build with no Syn function deployed keeps working precisely as it does today.

create extension if not exists vector;

-- exercise_embeddings ---------------------------------------------------
--
-- One row per catalogue exercise, keyed on the same id as
-- `catalogue_exercises` so a lookup never has to join on anything but a
-- primary key. `content` is kept beside the vector on purpose: it is exactly
-- what was embedded, and a mismatch between it and the exercise's current
-- name or instructions is how a stale embedding is noticed -- rows are
-- re-embedded, never edited, so this column is what proves whether that
-- happened.
--
-- 384 dimensions because `gte-small` is a 384-dimension model. This is a
-- property of the model, not a tuning choice -- changing the embedding model
-- later means a new column, a full re-embed, and a migration, not an ALTER.

create table if not exists public.exercise_embeddings (
    exercise_id  text primary key
        references public.catalogue_exercises (id) on delete cascade,
    content      text not null,
    embedding    vector(384) not null,
    updated_at   timestamptz not null default now()
);

comment on table public.exercise_embeddings is
    'One row per catalogue exercise. Written by supabase/functions/syn''s backfill route; read by match_exercises.';

-- HNSW over IVFFlat: at the catalogue's current size (~1,300 rows) either
-- costs nothing at query time, but HNSW needs no training step and no `lists`
-- parameter to keep re-tuning as the catalogue grows -- one less thing to get
-- wrong on a table nobody is watching closely.
create index if not exists exercise_embeddings_hnsw_idx
    on public.exercise_embeddings
    using hnsw (embedding vector_cosine_ops);

-- condition_guidance ------------------------------------------------------
--
-- Human-written, ideally clinician-reviewed guidance for a declared condition
-- -- an injury, a diagnosis, an allergen pattern. This is the one table in the
-- retrieval path whose content Syn is allowed to repeat as authoritative
-- rather than generate: `body` is retrieved verbatim into the prompt, and
-- `avoid` is enforced as a hard SQL filter in `match_exercises`, not handed to
-- the model as a suggestion it might not follow.
--
-- Empty on creation. Populating it is explicitly not something this migration
-- can do -- it needs a named list of conditions to support and, for anything
-- medical, a clinician's review of the text. See the seed stub at the bottom:
-- it inserts rows with `body = ''`, which `match_exercises` treats as "not
-- ready to serve" and skips, so an unfilled condition degrades to silence
-- rather than to empty or wrong advice.

create table if not exists public.condition_guidance (
    id          text primary key,
    -- Matches an entry in ai_profile.conditions (src/db/schema/ai.ts), so a
    -- user's declared condition is a direct lookup key, not a fuzzy match.
    condition   text not null,
    locale      text not null default 'en',
    title       text not null,
    body        text not null default '',
    -- Movement patterns to exclude, matched against
    -- catalogue_exercises.primary_muscle_groups / equipment by
    -- match_exercises. Free text by design: the taxonomy a clinician reaches
    -- for ("loaded knee flexion", "axial spinal loading") does not line up
    -- with the catalogue's own muscle-group vocabulary, and forcing one onto
    -- the other would either lose precision or require maintaining a mapping
    -- table nobody asked for. match_exercises does a case-insensitive
    -- substring match against the exercise name and both muscle-group
    -- columns, which is coarse but conservative -- false positives exclude a
    -- safe exercise, false negatives do not, and the coarse direction is the
    -- one that is safe to be wrong in.
    avoid       text[] not null default '{}',
    embedding   vector(384),
    created_at  timestamptz not null default now(),
    updated_at  timestamptz not null default now(),
    unique (condition, locale)
);

comment on table public.condition_guidance is
    'Human-authored guidance per declared condition. body retrieved verbatim into the prompt; avoid enforced as a hard filter, never a model suggestion.';

create index if not exists condition_guidance_condition_idx
    on public.condition_guidance (condition, locale);

-- match_exercises -----------------------------------------------------------
--
-- The retrieval call itself: semantic similarity, narrowed first by two hard
-- filters that are never left to the model's judgement.
--
--   * `p_equipment` -- when given, a row is excluded unless every item its
--     `equipment` column lists is in the caller's set (bodyweight, an empty
--     equipment list, always passes). Mirrors the exact rule
--     src/crud/ai/index.ts's `buildCandidates` already applies locally, so
--     retrieval and the non-retrieval fallback agree on what "usable
--     equipment" means.
--   * `p_block_patterns` -- when given, a row is excluded if its name or
--     either muscle-group column contains any pattern as a case-insensitive
--     substring. This is the enforcement side of `condition_guidance.avoid`:
--     the caller collects `avoid` across every condition the user declared
--     and passes the union here, so a movement a clinician flagged never
--     reaches the model, rather than reaching it as a instruction it might
--     not follow.
--
-- Both filters are SQL `where` clauses over rows the vector search already
-- ranked, not a post-filter in application code -- an excluded row costs
-- nothing extra to exclude and can never leak through a code path that forgot
-- to check.
--
-- `security invoker`: RLS still applies, though at the time of writing
-- neither table it reads carries a restrictive policy for the service-role
-- caller this function is meant for.

create or replace function public.match_exercises(
    p_embedding       vector(384),
    p_match_count     integer default 60,
    p_equipment       text[] default null,
    p_block_patterns  text[] default null
)
returns table (
    id          text,
    name        text,
    category    text,
    similarity  double precision
)
language sql
stable
security invoker
set search_path = public
as $$
    select
        e.id,
        e.name,
        e.category,
        1 - (v.embedding <=> p_embedding) as similarity
    from public.exercise_embeddings v
    join public.catalogue_exercises e on e.id = v.exercise_id
    where e.is_active
        and (
            -- No declared equipment -- p_equipment null or empty -- means no
            -- filtering at all, matching src/crud/ai/index.ts's
            -- `buildCandidates` exactly: an incomplete profile should still
            -- produce a usable plan rather than an empty candidate set, so
            -- this is deliberately not "bodyweight only".
            p_equipment is null
            or cardinality(p_equipment) = 0
            or jsonb_array_length(e.equipment) = 0
            or (
                select bool_and(item = any(p_equipment))
                from jsonb_array_elements_text(e.equipment) as item
            )
        )
        and (
            p_block_patterns is null
            or not exists (
                select 1
                from unnest(p_block_patterns) as pattern
                where e.name ilike '%' || pattern || '%'
                    or exists (
                        select 1 from jsonb_array_elements_text(e.primary_muscle_groups) m
                        where m ilike '%' || pattern || '%'
                    )
                    or exists (
                        select 1 from jsonb_array_elements_text(e.secondary_muscle_groups) m
                        where m ilike '%' || pattern || '%'
                    )
            )
        )
    order by v.embedding <=> p_embedding
    limit greatest(1, least(coalesce(p_match_count, 60), 100));
$$;

comment on function public.match_exercises is
    'Vector search over exercise_embeddings, narrowed by equipment and condition_guidance.avoid as hard SQL filters. Called by supabase/functions/syn with service_role.';

-- match_condition_guidance --------------------------------------------------
--
-- The companion lookup for declared conditions: a direct, non-vector read,
-- since matching "type_2_diabetes" against a handful of rows does not need a
-- similarity search -- it needs the row with that exact condition, in the
-- user's locale where one exists, falling back to English otherwise. Kept as
-- a function rather than a raw PostgREST filter so the locale fallback lives
-- in one place instead of being reconstructed by every caller.

create or replace function public.match_condition_guidance(
    p_conditions  text[],
    p_locale      text default 'en'
)
returns table (
    condition  text,
    title      text,
    body       text,
    avoid      text[]
)
language sql
stable
security invoker
set search_path = public
as $$
    select distinct on (g.condition)
        g.condition,
        g.title,
        g.body,
        g.avoid
    from public.condition_guidance g
    where g.condition = any(p_conditions)
        and g.body <> ''
    order by g.condition, (g.locale = p_locale) desc, (g.locale = 'en') desc;
$$;

comment on function public.match_condition_guidance is
    'Guidance for a set of declared conditions, in the caller''s locale where written, English otherwise. Rows with an empty body (not yet authored) are skipped.';

-- Row-level security ----------------------------------------------------
--
-- Neither table is public reference data the way the catalogue is -- there is
-- no reason for an anonymous device to read raw vectors or condition text
-- directly, and every legitimate read goes through match_exercises /
-- match_condition_guidance from the Syn function, which holds the
-- service-role key and bypasses RLS entirely. RLS is enabled with no policies
-- at all, which denies every row to anon and authenticated by default -- the
-- safe default for a table with no public-read requirement, unlike the
-- catalogue tables in 0004.

alter table public.exercise_embeddings enable row level security;
alter table public.condition_guidance enable row level security;

revoke execute on function public.match_exercises(vector, integer, text[], text[])
    from public, anon, authenticated;
grant execute on function public.match_exercises(vector, integer, text[], text[])
    to service_role;

revoke execute on function public.match_condition_guidance(text[], text)
    from public, anon, authenticated;
grant execute on function public.match_condition_guidance(text[], text)
    to service_role;

-- ============================================================
-- 0006_push_tokens.sql
-- ============================================================

-- Where a device's push token lives, so something server-side can actually
-- send to it. Nothing before this migration could: `epsToken` and
-- `nativeToken` are columns on the local `user` row, and both are listed as
-- `deviceOnly` in src/services/backup/tables.ts on purpose -- "this device
-- describing itself... restoring it onto a different phone would be wrong."
-- That reasoning is sound for account restore, but it means no server-side
-- code has ever been able to see a token to push to. This table is the
-- narrow, purpose-built exception: not a mirror of local SQLite, not part of
-- account restore, just a device telling the project where to reach it.
--
-- Account-gated, unlike the catalogue in 0004. Sending a push needs somewhere
-- durable to read a token back from later, and there is no anonymous
-- equivalent of `auth.uid()` to scope an unauthenticated device's row to --
-- so, like Syn itself, this is a feature that needs a signed-in account.
-- `src/services/push-registration.ts` is the one place that writes it,
-- through the ordinary Supabase client and the user's own session, not
-- through the sync-queue/backup path 0001 and 0002 use: there is no local
-- table to mirror, so there is nothing for that machinery to queue.

create table if not exists public.push_tokens (
    id                text primary key,
    account_id        uuid not null default auth.uid(),
    expo_push_token   text not null,
    -- Base language tag only ('en', 'hi'), matching what the app's own
    -- `resolveLanguageName` (src/ai/prompt.ts) already normalises locales
    -- down to. Determines which language `supabase/functions/push-nudge`
    -- picks a message in.
    locale            text not null default 'en',
    platform          text not null check (platform in ('ios', 'android')),
    created_at        timestamptz not null default now(),
    updated_at        timestamptz not null default now(),
    unique (account_id, expo_push_token)
);

comment on table public.push_tokens is
    'One row per device registered for remote push. Written by src/services/push-registration.ts; read by supabase/functions/push-nudge.';

create index if not exists push_tokens_account_idx on public.push_tokens (account_id);

alter table public.push_tokens enable row level security;

drop policy if exists push_tokens_owner on public.push_tokens;
create policy push_tokens_owner
    on public.push_tokens
    for all
    to authenticated
    using (account_id = auth.uid())
    with check (account_id = auth.uid());

-- due_push_recipients ------------------------------------------------------
--
-- Who a daily nudge should actually reach: someone with a registered device
-- who has not completed a workout yet today, in their own timezone-naive
-- local calendar day. Everyone else already did the thing the notification
-- would have nudged them to do, and pushing them anyway is exactly the kind
-- of untargeted noise that gets an app's notifications turned off entirely.
--
-- `security definer` here, deliberately unlike `catalogue_page` and
-- `match_exercises`: this reads across every account's `workouts` row to
-- decide eligibility, which is not something any single caller's RLS grant
-- covers, and there is no anon or authenticated caller this should ever be
-- reachable by regardless -- see the revoke below. Only `service_role` can
-- call it, exactly the same restriction 0005 puts on `match_exercises`.

create or replace function public.due_push_recipients()
returns table (
    account_id       uuid,
    expo_push_token  text,
    locale           text
)
language sql
stable
security definer
set search_path = public
as $$
    select
        t.account_id,
        t.expo_push_token,
        t.locale
    from public.push_tokens t
    where not exists (
        select 1
        from public.workouts w
        where w.account_id = t.account_id
            and w.status = 'completed'
            and w.completed_at >= extract(epoch from date_trunc('day', now())) * 1000
    );
$$;

comment on function public.due_push_recipients is
    'Devices to nudge today: registered, with no workout completed since local midnight (UTC-approximated). Called only by supabase/functions/push-nudge with service_role.';

revoke execute on function public.due_push_recipients() from public, anon, authenticated;
grant execute on function public.due_push_recipients() to service_role;

-- Scheduling ------------------------------------------------------------
--
-- Not enabled by this migration. `pg_cron` and `pg_net` are both
-- Supabase-provided extensions but are off by default on a new project, and
-- turning them on here would fail the whole migration on a project where
-- they are not yet enabled -- worse than leaving one manual step. Enable both
-- from Database > Extensions in the dashboard, then run once:
--
--   select cron.schedule(
--     'push-nudge-daily',
--     '0 14 * * *',  -- 14:00 UTC; adjust to whenever your audience trains
--     $$
--     select net.http_post(
--       url := 'https://<project-ref>.supabase.co/functions/v1/push-nudge/run',
--       headers := jsonb_build_object(
--         'Authorization',
--         'Basic ' || encode(convert_to('<ADMIN_USER>:<ADMIN_PASSWORD>', 'utf8'), 'base64')
--       )
--     );
--     $$
--   );
--
-- Same basic-auth credentials already set for the CMS and the backfill
-- function (`supabase secrets set ADMIN_USER=… ADMIN_PASSWORD=…`), reused
-- here rather than a fourth secret to manage.

-- ============================================================
-- 0008_food_catalogue.sql
-- ============================================================

-- The food catalogue: new. `meal_item` (0002) is deliberately freeform text —
-- there was never a catalogue to reference. This adds one, on the same model
-- as `catalogue_exercises` (0004) and its retrieval layer (0005): a reference
-- table anyone can read, an embeddings table only `service_role` can read, and
-- a `match_foods` function the AI diet planner calls the same way
-- `supabase/functions/syn` already calls `match_exercises`.
--
-- `meal_item` is untouched. Logging a meal by typing "150 g chicken breast"
-- keeps working exactly as it does today; this table is additive, for the AI
-- path to draw suggestions from, not a rewrite of how a meal gets logged.

create extension if not exists vector;

-- catalogue_foods ------------------------------------------------------------

create table if not exists public.catalogue_foods (
    id             text primary key,
    name           text not null,
    -- Free text on purpose, same reasoning as catalogue_exercises.category:
    -- a fixed enum would need a migration every time the CMS wants a new one.
    category       text not null default 'other',
    -- Per this serving, not per 100g — matches how meal_item stores macros,
    -- so a matched food's numbers can be copied onto a meal_item unchanged.
    serving_size   text not null,
    calories       real not null default 0,
    protein_g      real not null default 0,
    carbs_g        real not null default 0,
    fat_g          real not null default 0,
    -- Same purpose as catalogue_exercises.is_active: the CMS's publish flag.
    -- No app read path filters on it today because there is no app read path
    -- yet — the AI planner is the only consumer — but match_foods below does.
    is_active      boolean not null default true,
    updated_at     bigint not null
);

create index if not exists catalogue_foods_category_idx
    on public.catalogue_foods (category);

-- food_embeddings -------------------------------------------------------

create table if not exists public.food_embeddings (
    food_id      text primary key
        references public.catalogue_foods (id) on delete cascade,
    content      text not null,
    embedding    vector(384) not null,
    updated_at   timestamptz not null default now()
);

comment on table public.food_embeddings is
    'One row per catalogue food. Written by the CMS''s publish hook via syn-backfill; read by match_foods.';

create index if not exists food_embeddings_hnsw_idx
    on public.food_embeddings
    using hnsw (embedding vector_cosine_ops);

-- match_foods -----------------------------------------------------------

create or replace function public.match_foods(
    p_embedding    vector(384),
    p_match_count  integer default 20
)
returns table (
    id          text,
    name        text,
    category    text,
    similarity  double precision
)
language sql
stable
security invoker
set search_path = public
as $$
    select
        f.id,
        f.name,
        f.category,
        1 - (v.embedding <=> p_embedding) as similarity
    from public.food_embeddings v
    join public.catalogue_foods f on f.id = v.food_id
    where f.is_active
    order by v.embedding <=> p_embedding
    limit greatest(1, least(coalesce(p_match_count, 20), 100));
$$;

comment on function public.match_foods is
    'Vector search over food_embeddings, active foods only. Called with service_role.';

-- Row-level security ----------------------------------------------------
--
-- catalogue_foods is public reference data, same as catalogue_exercises:
-- readable by anyone, writable only by the service-role key (the CMS).
-- food_embeddings is not — same as exercise_embeddings, no public-read case.

alter table public.catalogue_foods enable row level security;

drop policy if exists catalogue_foods_read on public.catalogue_foods;
create policy catalogue_foods_read on public.catalogue_foods
    for select to anon, authenticated using (true);

alter table public.food_embeddings enable row level security;

revoke execute on function public.match_foods(vector, integer)
    from public, anon, authenticated;
grant execute on function public.match_foods(vector, integer)
    to service_role;

-- ============================================================
-- 0009_training_environment.sql
-- ============================================================

-- Where the user trains: 'home' (bodyweight only) or 'gym' (equipment
-- available). Mirrors `ai_profile.trainingEnvironment` in the app's local
-- SQLite (src/db/schema/ai.ts) and is carried by the backup map in
-- src/services/backup/tables.ts, so an existing account picks the column up
-- on its next push without a re-upload.
--
-- Nullable with no default: null means "never asked" and is a real state, not
-- a missing one — see the field's own comment in src/db/schema/ai.ts.

alter table public.training_profiles
    add column if not exists training_environment text;

-- ============================================================
-- 0012_ai_usage_report.sql
-- ============================================================

-- Reports and refunds for the AI plan-build quota in 0011, used by
-- `supabase/functions/syn-complete`.
--
-- `ai_consume` keeps its signature and its decisions. It now also returns the
-- month's `plan_count` (after this request, when it was counted) and the
-- `month` it was counted in, so the function can tell the app how many builds
-- are left (`X-Syn-Builds-Remaining`). The extra keys are additive.
--
-- `ai_refund` gives one plan build back when the build failed before the person
-- got anything: the provider errored, timed out, cut the reply off, or the app
-- hung up. It takes the month the build was counted in, so a build that
-- straddles midnight UTC on the last day is refunded where it was charged. The
-- rate-limit window is not refunded, so failed builds still pace a caller.
--
-- Service role only, like 0011.
--
-- NOT APPLIED. Apply after 0011 with `supabase db push` (or paste into the SQL
-- editor).

create or replace function public.ai_consume(
    p_user uuid,
    p_is_plan boolean,
    p_monthly_limit integer,
    p_rate_limit integer,
    p_window_seconds integer
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_month text := to_char(now() at time zone 'utc', 'YYYY-MM');
    v_row public.ai_usage;
    v_window_open boolean;
    v_plan_count integer;
begin
    insert into public.ai_usage (user_id, month)
    values (p_user, v_month)
    on conflict (user_id, month) do nothing;

    -- Lock the row so two simultaneous requests cannot both slip under a limit.
    select * into v_row
    from public.ai_usage
    where user_id = p_user and month = v_month
    for update;

    v_window_open := v_row.window_start + make_interval(secs => p_window_seconds) > now();

    if v_window_open and v_row.window_count >= p_rate_limit then
        return jsonb_build_object(
            'allowed', false,
            'reason', 'rate_limit',
            'retry_after', greatest(
                1,
                ceil(extract(epoch from (v_row.window_start + make_interval(secs => p_window_seconds) - now())))::integer
            ),
            'plan_count', v_row.plan_count,
            'month', v_month
        );
    end if;

    if p_is_plan and v_row.plan_count >= p_monthly_limit then
        return jsonb_build_object(
            'allowed', false,
            'reason', 'monthly_quota',
            'plan_count', v_row.plan_count,
            'month', v_month
        );
    end if;

    update public.ai_usage
    set
        plan_count = plan_count + case when p_is_plan then 1 else 0 end,
        window_start = case when v_window_open then window_start else now() end,
        window_count = case when v_window_open then window_count + 1 else 1 end,
        updated_at = now()
    where user_id = p_user and month = v_month
    returning plan_count into v_plan_count;

    return jsonb_build_object('allowed', true, 'plan_count', v_plan_count, 'month', v_month);
end;
$$;

-- Returns the month's `plan_count` after the refund, or null if there is no row.
create or replace function public.ai_refund(p_user uuid, p_month text)
returns integer
language sql
security definer
set search_path = public
as $$
    update public.ai_usage
    set plan_count = greatest(plan_count - 1, 0), updated_at = now()
    where user_id = p_user and month = p_month
    returning plan_count;
$$;

revoke all on function public.ai_refund(uuid, text) from public, anon, authenticated;
grant execute on function public.ai_refund(uuid, text) to service_role;

-- ============================================================
-- 0013_awards.sql
-- ============================================================

-- Awards: the catalogue the CMS publishes, and the awards each account earned.
--
-- `catalogue_awards` is written only by the Payload CMS (cms-payload, the
-- Awards collection) with the service role, and read by every app install,
-- signed in or not, the way `catalogue_exercises` is. The app ships the same
-- awards built in, so an empty or unreachable catalogue changes nothing; a row
-- here overrides the built-in award of the same id, and `is_active = false`
-- hides one.
--
-- `metric` names the figure the app measures (see AWARD_METRICS in
-- src/screens/awards/data.ts). `target` null means "the person's own goal for
-- that figure" (their calorie, water or weekly session goal). `name` and
-- `description` are keyed by locale, e.g. {"en": "...", "hi": "..."};
-- descriptions may use {{value}} and {{target}}.

create table if not exists public.catalogue_awards (
    id           text primary key,
    metric       text not null,
    target       integer,
    repeat       text not null default 'once' check (repeat in ('once', 'daily', 'weekly')),
    award_group  text not null default 'workouts' check (award_group in ('daily', 'workouts')),
    shape        text not null default 'circle' check (shape in ('circle', 'square', 'diamond')),
    symbol       text not null default 'trophy',
    color        text not null default '#D6F25A',
    name         jsonb not null default '{}'::jsonb,
    description  jsonb not null default '{}'::jsonb,
    sort_order   integer not null default 0,
    is_active    boolean not null default true,
    updated_at   timestamptz not null default now()
);

alter table public.catalogue_awards enable row level security;

drop policy if exists catalogue_awards_read on public.catalogue_awards;
create policy catalogue_awards_read
    on public.catalogue_awards
    for select
    to anon, authenticated
    using (true);

-- The awards an account earned, backed up like everything in 0001. Mirrors the
-- local `award_earned` table (src/db/schema/award.ts) through its entry in
-- src/services/backup/tables.ts. `id` is `<user id>_<award id>_<period>`, set
-- by the device, so the same award earned twice for one period is one row.

create table if not exists public.awards_earned (
    id           text primary key,
    account_id   uuid not null default auth.uid(),
    user_id      text not null,
    award_id     text not null,
    period       text not null,
    value        integer not null,
    created_at   bigint,
    updated_at   bigint,
    synced_at    timestamptz not null default now()
);

create index if not exists awards_earned_account_idx
    on public.awards_earned (account_id);

alter table public.awards_earned enable row level security;

drop policy if exists awards_earned_owner on public.awards_earned;
create policy awards_earned_owner
    on public.awards_earned
    for all
    to authenticated
    using (account_id = auth.uid())
    with check (account_id = auth.uid());

commit;

-- Let the API see the new tables and functions straight away.
notify pgrst, 'reload schema';
