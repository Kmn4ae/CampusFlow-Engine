-- Step 0 of the student-council ledger: organizations, per-fiscal-year roles and memberships, profiles.
-- Read-only for signed-in users; only the operator (service_role) writes until the approval flow exists.
-- RLS policies call SECURITY DEFINER helpers instead of querying memberships inline, so a policy on
-- memberships never re-enters itself (42P17). Safe to run more than once.
begin;

create table if not exists public.organizations (
    id bigint generated always as identity primary key,
    slug text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    name text not null check (btrim(name) <> ''),
    fiscal_start_month smallint not null default 1 check (fiscal_start_month between 1 and 12),
    created_at timestamptz not null default now()
);

create table if not exists public.org_roles (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    name text not null check (btrim(name) <> ''),
    sort_order smallint not null default 0,
    can_confirm boolean not null default false,
    can_approve boolean not null default false,
    can_proxy_approve boolean not null default false,
    created_at timestamptz not null default now(),
    unique (org_id, name),
    unique (org_id, id)
);

create table if not exists public.fiscal_years (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    year integer not null,
    cabinet_name text not null default '',
    starts_on date not null,
    ends_on date not null,
    status text not null default 'pending' check (status in ('pending', 'open', 'closed')),
    closed_at timestamptz,
    created_at timestamptz not null default now(),
    check (ends_on > starts_on),
    check ((status = 'closed') = (closed_at is not null)),
    unique (org_id, year),
    unique (org_id, id)
);

-- At most one writable year per organization
create unique index if not exists fiscal_years_one_open_per_org
    on public.fiscal_years (org_id) where status = 'open';

-- One row per person x role; holding two roles in a year (concurrent office) is two rows
create table if not exists public.memberships (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    role_id bigint not null,
    user_id uuid not null references auth.users(id),
    status text not null default 'active' check (status in ('active', 'revoked')),
    appointed_via text not null check (appointed_via in ('operator', 'consent')),
    revoked_at timestamptz,
    revoked_reason text not null default '',
    created_at timestamptz not null default now(),
    -- Composite keys keep a year and a role from another organization out of the same row
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    foreign key (org_id, role_id) references public.org_roles(org_id, id),
    check ((status = 'revoked') = (revoked_at is not null)),
    check (status <> 'revoked' or btrim(revoked_reason) <> '')
);

-- One active holder per role per year
create unique index if not exists memberships_one_active_per_role
    on public.memberships (fiscal_year_id, role_id) where status = 'active';
create index if not exists memberships_active_user
    on public.memberships (user_id, org_id, fiscal_year_id) where status = 'active';

create table if not exists public.profiles (
    user_id uuid primary key references auth.users(id) on delete cascade,
    full_name text not null check (btrim(full_name) <> ''),
    created_at timestamptz not null default now()
);

-- Permission helpers (run as owner so policies on memberships do not recurse)
create or replace function public.is_org_member(p_org bigint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1
        from public.memberships m
        where m.org_id = p_org
          and m.user_id = (select auth.uid())
          and m.status = 'active'
    );
$$;

-- A year is readable by its own officers and by officers of any later year (past ledgers stay viewable);
-- officers never see a later year's ledger.
create or replace function public.can_read_year(p_year bigint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1
        from public.fiscal_years target
        join public.fiscal_years mine
            on mine.org_id = target.org_id
           and mine.year >= target.year
        join public.memberships m
            on m.fiscal_year_id = mine.id
        where target.id = p_year
          and m.user_id = (select auth.uid())
          and m.status = 'active'
    );
$$;

-- A name is readable when the caller can read a year that person served in (revoked officers included),
-- so names follow the same rule as the ledgers and a later year's officers stay hidden.
create or replace function public.shares_org_with(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select p_user = (select auth.uid())
        or exists (
            select 1
            from public.memberships other
            where other.user_id = p_user
              and public.can_read_year(other.fiscal_year_id)
        );
$$;

revoke all on function public.is_org_member(bigint) from public, anon;
revoke all on function public.can_read_year(bigint) from public, anon;
revoke all on function public.shares_org_with(uuid) from public, anon;
grant execute on function public.is_org_member(bigint) to authenticated, service_role;
grant execute on function public.can_read_year(bigint) to authenticated, service_role;
grant execute on function public.shares_org_with(uuid) to authenticated, service_role;

-- Signed-in users only read; Supabase's default grants are narrowed explicitly
alter table public.organizations enable row level security;
alter table public.org_roles enable row level security;
alter table public.fiscal_years enable row level security;
alter table public.memberships enable row level security;
alter table public.profiles enable row level security;

revoke all on public.organizations, public.org_roles, public.fiscal_years, public.memberships, public.profiles
    from anon;
revoke insert, update, delete, truncate, references, trigger
    on public.organizations, public.org_roles, public.fiscal_years, public.memberships, public.profiles
    from authenticated;
grant select on public.organizations, public.org_roles, public.fiscal_years, public.memberships, public.profiles
    to authenticated;

drop policy if exists "members_read_organizations" on public.organizations;
create policy "members_read_organizations"
    on public.organizations
    for select
    to authenticated
    using ((select public.is_org_member(id)));

drop policy if exists "members_read_org_roles" on public.org_roles;
create policy "members_read_org_roles"
    on public.org_roles
    for select
    to authenticated
    using ((select public.is_org_member(org_id)));

drop policy if exists "readers_read_fiscal_years" on public.fiscal_years;
create policy "readers_read_fiscal_years"
    on public.fiscal_years
    for select
    to authenticated
    using ((select public.can_read_year(id)));

drop policy if exists "readers_read_memberships" on public.memberships;
create policy "readers_read_memberships"
    on public.memberships
    for select
    to authenticated
    using ((select public.can_read_year(fiscal_year_id)));

drop policy if exists "org_peers_read_profiles" on public.profiles;
create policy "org_peers_read_profiles"
    on public.profiles
    for select
    to authenticated
    using ((select public.shares_org_with(user_id)));

commit;
