-- Personal "read" stamp for a card's comments. Opening a card records the newest
-- comment the person has seen; the web app shows a blue dot on cards that have a
-- newer comment by someone else. Each person has their own stamp, so one person
-- reading a card never clears the dot for anyone else.
create table public.card_comment_reads (
  user_id uuid not null references public.profiles(id) on delete cascade,
  card_id uuid not null references public.cards(id) on delete cascade,
  read_through timestamptz not null,
  primary key (user_id, card_id)
);
create index card_comment_reads_card_id_idx on public.card_comment_reads (card_id);

alter table public.card_comment_reads enable row level security;

revoke all on public.card_comment_reads from public, anon, authenticated, service_role;
grant select on public.card_comment_reads to authenticated;
grant insert (user_id, card_id, read_through), update (read_through) on public.card_comment_reads to authenticated;
grant all on public.card_comment_reads to service_role;

create policy read_own_card_comment_reads
on public.card_comment_reads for select to authenticated
using (user_id = (select auth.uid()) and (select private.has_password_access()));

create policy insert_own_card_comment_reads
on public.card_comment_reads for insert to authenticated
with check (user_id = (select auth.uid()) and private.can_access_card(card_id));

create policy update_own_card_comment_reads
on public.card_comment_reads for update to authenticated
using (user_id = (select auth.uid()) and private.can_access_card(card_id))
with check (user_id = (select auth.uid()) and private.can_access_card(card_id));

-- The stamp only moves forward and never past the current time, so an older tab
-- or another device can never bring back a dot for comments already read.
create function public.mark_card_comments_read(p_card uuid, p_through timestamptz)
returns timestamptz language plpgsql security invoker set search_path = '' as $$
declare v_through timestamptz;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if p_card is null or p_through is null then raise exception 'Card and time required'; end if;
  insert into public.card_comment_reads as r (user_id, card_id, read_through)
  values (auth.uid(), p_card, least(p_through, now()))
  on conflict (user_id, card_id)
  do update set read_through = greatest(r.read_through, excluded.read_through)
  returning r.read_through into v_through;
  return v_through;
end;
$$;
revoke all on function public.mark_card_comments_read(uuid, timestamptz) from public, anon;
grant execute on function public.mark_card_comments_read(uuid, timestamptz) to authenticated;
