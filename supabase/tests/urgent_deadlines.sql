-- Run as the migration owner. All fixtures and emitted notifications roll back in a subtransaction.
-- Session identifiers stay inside Postgres; no tokens/passwords/session data are returned.
do $qa$
declare
  actor record; workspace uuid; project uuid; urgent uuid; custom uuid;
  qa_workspace uuid := gen_random_uuid(); qa_card uuid; edit_id uuid;
  result jsonb; saved public.cards; activation timestamptz; allowed boolean; exercised integer := 0;
  tomorrow date := (current_timestamp at time zone 'Europe/Vienna')::date + 1;
begin
  begin
    for actor in
      select distinct on (p.role) p.id,p.role,p.default_workspace_id,session.id as session_id
      from public.profiles p join public.account_security sec on sec.user_id=p.id
      join auth.sessions session on session.user_id=p.id and session.created_at>=sec.password_changed_at
      where p.active and not sec.password_change_required and sec.password_changed_at is not null
        and (session.not_after is null or session.not_after>now())
      order by p.role,p.name,session.created_at desc
    loop
      perform set_config('request.jwt.claims',jsonb_build_object('sub',actor.id,'role','authenticated','session_id',actor.session_id)::text,true);
      execute 'set local role authenticated';
      if not private.has_password_access() then raise exception 'QA must use an existing valid account session'; end if;
      workspace := actor.default_workspace_id;
      select id into project from public.columns where workspace_id=workspace and kind='project' and archived_at is null order by position limit 1;
      select id into urgent from public.labels where workspace_id=workspace and system_key='urgent';
      select id into custom from public.labels where workspace_id=workspace and system_key is null order by id limit 1;
      if project is null or urgent is null or custom is null then raise exception 'QA workspace needs project and label fixtures'; end if;
      qa_card := gen_random_uuid(); edit_id := gen_random_uuid();
      insert into public.cards(id,workspace_id,title,column_id,project_id,label_ids,urgent_due_on,due_at)
        values(qa_card,workspace,'Urgent transactional QA',project,project,array[custom],tomorrow,'2000-01-01T12:00:00Z');
      select * into saved from public.cards where id=qa_card;
      if saved.urgent_due_on<>tomorrow or not urgent=any(saved.label_ids) or not custom=any(saved.label_ids) then raise exception 'Urgent create did not synchronize labels'; end if;

      activation := saved.urgent_marked_at;
      if activation is null then raise exception 'Urgency has no activation order'; end if;
      update public.cards set urgent_marked_at='1900-01-01Z' where id=qa_card;
      if not exists(select 1 from public.cards where id=qa_card and urgent_marked_at=activation) then raise exception 'Activation can be forged'; end if;
      -- A normal label edit cannot silently remove urgency.
      update public.cards set label_ids=array[custom] where id=qa_card;
      if not exists(select 1 from public.cards where id=qa_card and urgent=any(label_ids)) then raise exception 'Unrelated label edits removed urgency'; end if;
      update public.cards set urgent_due_on=null where id=qa_card;
      if exists(select 1 from public.cards where id=qa_card and urgent=any(label_ids)) then raise exception 'Urgent removal left its label'; end if;
      begin
        update public.cards set label_ids=array[urgent,custom] where id=qa_card;
        raise exception 'Missing deadline accepted' using errcode='XX000';
      exception when check_violation then null; end;
      begin
        update public.cards set urgent_due_on=tomorrow-2 where id=qa_card;
        raise exception 'Past deadline accepted' using errcode='XX000';
      exception when check_violation then null; end;

      perform public.card_edit_session(edit_id,'begin',qa_card,null);
      result := public.card_edit_session(edit_id,'mutate',qa_card,
        jsonb_build_object('type','card.update','id',qa_card,'patch',jsonb_build_object('urgent_due_on',tomorrow)));
      if not exists(select 1 from jsonb_array_elements(result->'events') e where e->>'field'='urgent_due_on') then raise exception 'Deadline missing from edit history'; end if;
      perform public.card_edit_session(edit_id,'close',qa_card,null);
      perform public.card_edit_session(edit_id,'undo',qa_card,null);
      select * into saved from public.cards where id=qa_card;
      if saved.urgent_due_on is not null or saved.urgent_marked_at is not null or urgent=any(saved.label_ids) or saved.due_at is distinct from timestamptz '2000-01-01T12:00:00Z' then raise exception 'Undo did not restore urgency or preserved imported due_at'; end if;
      update public.cards set urgent_due_on=tomorrow where id=qa_card;
      edit_id := gen_random_uuid();
      perform public.card_edit_session(edit_id,'begin',qa_card,null);
      perform public.card_edit_session(edit_id,'mutate',qa_card,
        jsonb_build_object('type','card.update','id',qa_card,'patch',jsonb_build_object('urgent_due_on',tomorrow+1)));
      perform public.card_edit_session(edit_id,'close',qa_card,null);
      perform public.card_edit_session(edit_id,'undo',qa_card,null);
      if not exists(select 1 from public.cards where id=qa_card and urgent_due_on=tomorrow and urgent=any(label_ids)) then raise exception 'Deadline edit undo was not atomic'; end if;

      if actor.role='admin' then
        begin
          update public.labels set name='Changed' where id=urgent;
          raise exception 'System label rename accepted' using errcode='XX000';
        exception when insufficient_privilege then null; end;
        begin
          delete from public.labels where id=urgent;
          if not exists(select 1 from public.labels where id=urgent) then raise exception 'System label deletion accepted' using errcode='XX000'; end if;
        exception when insufficient_privilege then null; end;
        begin
          insert into public.labels(workspace_id,name,color,system_key) values(workspace,'Urgent','rose','urgent');
          raise exception 'Forged system label accepted' using errcode='XX000';
        exception when insufficient_privilege then null; end;
        begin
          insert into public.labels(workspace_id,name,color) values(workspace,'urgent','green');
          raise exception 'Reserved name accepted' using errcode='XX000';
        exception when check_violation then null; end;
        insert into public.workspaces(id,name,color) values(qa_workspace,'Urgent transactional seed QA','green');
        if (select count(*) from public.labels where workspace_id=qa_workspace and system_key='urgent')<>1 then raise exception 'New workspace did not get its fixed Urgent label'; end if;
      else
        allowed := false;
        begin
          update public.labels set name='Changed' where id=urgent;
        exception when insufficient_privilege then null; end;
        select name='Changed' into allowed from public.labels where id=urgent;
        if allowed then raise exception 'Member changed the fixed system tag'; end if;
      end if;
      exercised := exercised+1;
      execute 'reset role';
    end loop;
    if exercised=0 then raise exception 'No valid existing session available for authenticated RLS verification'; end if;
    -- This exception rolls back every fixture, edit session, revision and notification above.
    raise exception 'Rollback successful Urgent QA fixtures' using errcode='PZ999';
  exception when sqlstate 'PZ999' then null;
  end;
  if exists(select 1 from public.cards where id=qa_card) or exists(select 1 from public.workspaces where id=qa_workspace) then raise exception 'QA fixtures were not rolled back'; end if;
end;
$qa$;
