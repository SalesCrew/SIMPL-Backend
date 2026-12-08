-- One-time feature tours ("Was ist neu" wizard, later others). A row means the person
-- finished the tour with "Alles klar"; the web app then never shows that tour again.
-- Rows are written once and never changed: people can read and insert only their own.
create table public.feature_tour_acknowledgements (
  user_id uuid not null references public.profiles(id) on delete cascade,
  tour text not null check (tour ~ '^[a-z0-9][a-z0-9-]{0,62}$'),
  acknowledged_at timestamptz not null default now(),
  primary key (user_id, tour)
);

alter table public.feature_tour_acknowledgements enable row level security;

revoke all on public.feature_tour_acknowledgements from public, anon, authenticated, service_role;
grant select on public.feature_tour_acknowledgements to authenticated;
-- The server sets acknowledged_at; clients only name the tour.
grant insert (user_id, tour) on public.feature_tour_acknowledgements to authenticated;
grant all on public.feature_tour_acknowledgements to service_role;

create policy read_own_feature_tour_acknowledgements
on public.feature_tour_acknowledgements for select to authenticated
using (user_id = (select auth.uid()) and (select private.has_password_access()));

create policy insert_own_feature_tour_acknowledgements
on public.feature_tour_acknowledgements for insert to authenticated
with check (user_id = (select auth.uid()) and (select private.has_password_access()));
