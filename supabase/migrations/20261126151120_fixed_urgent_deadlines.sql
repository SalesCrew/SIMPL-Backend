-- A protected workspace label and a separate date-only deadline preserve imported due_at history.
alter table public.labels add column system_key text
  constraint labels_system_key_valid check (system_key is null or system_key = 'urgent');
create unique index labels_workspace_system_key on public.labels(workspace_id,system_key) where system_key is not null;
alter table public.cards add column urgent_due_on date
  constraint cards_urgent_due_on_finite check (urgent_due_on is null or urgent_due_on between date '1900-01-01' and date '9999-12-31');
alter table public.cards add column urgent_marked_at timestamptz;
alter table public.cards add constraint cards_urgency_pair check ((urgent_due_on is null) = (urgent_marked_at is null));
create index cards_workspace_urgent_due on public.cards(workspace_id,urgent_due_on)
  where urgent_due_on is not null and deleted_at is null;

-- Generated IDs stay database-owned; no card, old label or historical due date is rewritten.
insert into public.labels(workspace_id,name,color,system_key)
select id,'Urgent','rose','urgent' from public.workspaces;

create function private.guard_system_label() returns trigger
language plpgsql security invoker set search_path = '' as $$
begin
  if tg_op = 'DELETE' then
    if old.system_key is not null and exists(select 1 from public.workspaces where id=old.workspace_id) then
      raise exception 'Das feste Urgent-Label kann nicht gelöscht werden.' using errcode='42501';
    end if;
    return old;
  end if;
  if tg_op = 'UPDATE' and old.system_key is not null and new is distinct from old then
    raise exception 'Das feste Urgent-Label kann nicht geändert werden.' using errcode='42501';
  end if;
  if tg_op = 'UPDATE' and new.system_key is distinct from old.system_key then
    raise exception 'Ein eigenes Label kann kein Systemlabel werden.' using errcode='42501';
  end if;
  -- Only a trusted migration or a nested workspace seed trigger may create system labels.
  if tg_op = 'INSERT' and new.system_key is not null
    and current_user not in ('postgres','supabase_admin','service_role') and pg_trigger_depth() < 2 then
    raise exception 'Systemlabels werden vom Workspace angelegt.' using errcode='42501';
  end if;
  if new.system_key = 'urgent' and (new.name <> 'Urgent' or new.color <> 'rose') then
    raise exception 'Ungültiges Systemlabel.' using errcode='23514';
  end if;
  if lower(trim(new.name)) = 'urgent' and new.system_key is distinct from 'urgent' then
    raise exception 'Urgent ist ein festes Label. Bitte wähle einen anderen Namen.' using errcode='23514';
  end if;
  return new;
end;
$$;
revoke all on function private.guard_system_label() from public,anon;
create trigger guard_system_label before insert or update or delete on public.labels
  for each row execute function private.guard_system_label();

-- Preserve existing workspace seeding and its invoker/RLS contract.
do $migration$
declare original text; updated text;
begin
  original := pg_get_functiondef('private.seed_workspace()'::regprocedure);
  updated := replace(original, '  return new;',
    '  insert into public.labels(workspace_id,name,color,system_key) values(new.id,''Urgent'',''rose'',''urgent'');
  return new;');
  if updated=original then raise exception 'Unexpected workspace seed definition'; end if;
  execute updated;
end;
$migration$;

create function private.sync_card_urgency() returns trigger
language plpgsql security invoker set search_path = '' as $$
declare urgent_label uuid; restoring boolean := false; changed boolean;
begin
  select id into urgent_label from public.labels where workspace_id=new.workspace_id and system_key='urgent';
  if tg_op='UPDATE' and current_user in ('postgres','supabase_admin') then
    select exists(select 1 from private.card_edit_sessions where card_id=new.id and owner_id=auth.uid() and undoing) into restoring;
  end if;
  if new.urgent_due_on is not null then
    if urgent_label is null then raise exception 'Das Urgent-Label fehlt. Bitte Workspace neu laden.' using errcode='23514'; end if;
    changed := true;
    if tg_op='UPDATE' then changed := new.urgent_due_on is distinct from old.urgent_due_on; end if;
    if changed and new.urgent_due_on < (current_timestamp at time zone 'Europe/Vienna')::date then
      if not restoring then raise exception 'Die Urgent Deadline muss heute oder in der Zukunft liegen.' using errcode='23514'; end if;
    end if;
    if not restoring then
      if tg_op='INSERT' then new.urgent_marked_at := clock_timestamp();
      elsif old.urgent_due_on is null then new.urgent_marked_at := clock_timestamp();
      else new.urgent_marked_at := old.urgent_marked_at; end if;
    end if;
    -- The canonical date owns the system tag. Editing other labels cannot accidentally clear urgency.
    if not urgent_label=any(new.label_ids) then new.label_ids := array_prepend(urgent_label,new.label_ids); end if;
  elsif urgent_label is not null and urgent_label=any(new.label_ids) then
    if tg_op='INSERT' then raise exception 'Für Urgent ist eine Deadline erforderlich.' using errcode='23514'; end if;
    if old.urgent_due_on is null then raise exception 'Für Urgent ist eine Deadline erforderlich.' using errcode='23514'; end if;
    new.label_ids := array_remove(new.label_ids,urgent_label);
  end if;
  if new.urgent_due_on is null then new.urgent_marked_at := null; end if;
  return new;
end;
$$;
revoke all on function private.sync_card_urgency() from public,anon;
-- Existing validation runs first; existing relationship checks see the synchronized label IDs.
create trigger za_sync_card_urgency before insert or update on public.cards
  for each row execute function private.sync_card_urgency();

-- Add the field to the established edit journal and its conflict-aware undo, without replacing unrelated behaviour.
do $migration$
declare original text; updated text;
begin
  original := pg_get_functiondef('private.card_edit_operation(uuid,text,uuid,jsonb,uuid)'::regprocedure);
  updated := replace(original,
    'k not in (''title'',''description'',''assignee_id'',''label_ids'',''checklists'')',
    'k not in (''title'',''description'',''assignee_id'',''label_ids'',''checklists'',''urgent_due_on'')');
  if updated=original then raise exception 'Unexpected card edit allowlist'; end if;
  original := updated;
  updated := replace(original, 'label_ids = case when p_action->''patch'' ? ''label_ids''',
    'urgent_due_on = case when p_action->''patch'' ? ''urgent_due_on'' then (p_action->''patch''->>''urgent_due_on'')::date else urgent_due_on end,
        label_ids = case when p_action->''patch'' ? ''label_ids''');
  if updated=original then raise exception 'Unexpected card edit assignment'; end if;
  original := updated;
  updated := replace(original, 'assignee_id = saved.assignee_id,label_ids = saved.label_ids,',
    'urgent_due_on = saved.urgent_due_on,urgent_marked_at = saved.urgent_marked_at,assignee_id = saved.assignee_id,label_ids = saved.label_ids,');
  if updated=original then raise exception 'Unexpected card undo assignment'; end if;
  original := updated;
  updated := replace(original, 'array[''title'',''description'',''assignee_id'',''label_ids'',''checklists'',''column_id''',
    'array[''title'',''description'',''assignee_id'',''label_ids'',''checklists'',''urgent_due_on'',''column_id''');
  if updated=original then raise exception 'Unexpected card edit event fields'; end if;
  execute updated;
end;
$migration$;

-- Deadline-only edits also produce normal workspace activity. Do not disturb imported due_at or its history.
do $migration$
declare original text; updated text;
begin
  original := pg_get_functiondef('private.notify_card_activity()'::regprocedure);
  updated := replace(original, 'or new.due_at is distinct from old.due_at',
    'or new.urgent_due_on is distinct from old.urgent_due_on or new.due_at is distinct from old.due_at');
  if updated=original then raise exception 'Unexpected activity change predicate'; end if;
  original := updated;
  updated := replace(original, 'and new.due_at is not distinct from old.due_at',
    'and new.urgent_due_on is not distinct from old.urgent_due_on and new.due_at is not distinct from old.due_at');
  if updated=original then raise exception 'Unexpected activity field predicates'; end if;
  original := updated;
  updated := replace(original, 'when new.due_at is distinct from old.due_at',
    'when new.urgent_due_on is distinct from old.urgent_due_on then
        case when new.urgent_due_on is null then ''Urgent entfernt'' when old.urgent_due_on is null then ''Als Urgent markiert'' else ''Urgent Deadline geändert'' end
      when new.due_at is distinct from old.due_at');
  if updated=original then raise exception 'Unexpected activity summary'; end if;
  execute updated;
end;
$migration$;

comment on column public.cards.urgent_due_on is 'Urgent deadline: inclusive calendar day in Europe/Vienna. Kept separate from imported due_at.';
comment on column public.cards.urgent_marked_at is 'Server-owned activation time for stable priority ties; retained across deadline edits and restored by undo.';
comment on column public.labels.system_key is 'Immutable system identity; urgent is first in the UI and requires cards.urgent_due_on.';
notify pgrst, 'reload schema';
