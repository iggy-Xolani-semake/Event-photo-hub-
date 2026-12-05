-- 0032 — allow large event videos
-- The existing direct-to-R2 upload path can stream large files without routing
-- bytes through Next.js. Raise the shared per-file ceiling to 2 GiB so videos
-- are not rejected by the event, package, or database guardrails.

alter table public.packages drop constraint if exists packages_file_size_range;
alter table public.packages add constraint packages_file_size_range
  check (max_file_size_bytes between 1048576 and 2147483648);

update public.packages
set max_file_size_bytes = 2147483648;

create or replace function public.assert_event_limits_within_caps()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.upload_limit is null or new.upload_limit < 1 or new.upload_limit > 1000 then
    raise exception 'UPLOAD_LIMIT_OUT_OF_RANGE';
  end if;

  if new.max_file_size_bytes is null
     or new.max_file_size_bytes < 1048576
     or new.max_file_size_bytes > 2147483648 then
    raise exception 'FILE_SIZE_OUT_OF_RANGE';
  end if;

  if new.max_files_per_upload is null
     or new.max_files_per_upload < 1
     or new.max_files_per_upload > 30 then
    raise exception 'FILES_PER_UPLOAD_OUT_OF_RANGE';
  end if;

  if new.guest_photo_limit is null
     or new.guest_photo_limit < 1
     or new.guest_photo_limit > 50 then
    raise exception 'GUEST_LIMIT_OUT_OF_RANGE';
  end if;

  return new;
end;
$$;

create or replace function public.apply_package_entitlements()
returns trigger language plpgsql set search_path=public as $$
declare p public.packages%rowtype;
begin
  if new.package_id is null then
    new.upload_limit := least(coalesce(new.upload_limit,100),100);
    new.max_file_size_bytes := least(coalesce(new.max_file_size_bytes,2147483648),2147483648);
    new.guest_photo_limit := least(coalesce(new.guest_photo_limit,10),10);
    new.max_files_per_upload := least(coalesce(new.max_files_per_upload,30),30);
    if tg_op = 'INSERT' then
      new.gallery_expires_at := new.created_at + interval '7 days';
    else
      new.gallery_expires_at := coalesce(new.gallery_expires_at,new.created_at + interval '7 days');
    end if;
    return new;
  end if;

  select * into p from public.packages where id=new.package_id;
  if not found then raise exception 'PACKAGE_NOT_FOUND'; end if;

  if tg_op='UPDATE' and new.package_id is distinct from old.package_id then
    new.upload_limit := least(new.upload_limit,p.photo_limit);
    new.guest_photo_limit := least(new.guest_photo_limit,p.guest_photo_limit);
    new.max_file_size_bytes := least(new.max_file_size_bytes,p.max_file_size_bytes,2147483648);
    new.max_files_per_upload := least(new.max_files_per_upload,p.max_files_per_upload);
  else
    if new.upload_limit > p.photo_limit then raise exception 'PACKAGE_PHOTO_LIMIT_EXCEEDED'; end if;
    if new.max_file_size_bytes > least(p.max_file_size_bytes,2147483648) then raise exception 'PACKAGE_FILE_SIZE_EXCEEDED'; end if;
    if new.guest_photo_limit > p.guest_photo_limit then raise exception 'PACKAGE_GUEST_LIMIT_EXCEEDED'; end if;
    if new.max_files_per_upload > p.max_files_per_upload then raise exception 'PACKAGE_BATCH_LIMIT_EXCEEDED'; end if;
  end if;

  if tg_op = 'INSERT' or new.package_id is distinct from old.package_id then
    new.gallery_expires_at := new.created_at + make_interval(days=>p.retention_days);
  else
    new.gallery_expires_at := coalesce(new.gallery_expires_at,new.created_at + make_interval(days=>p.retention_days));
  end if;

  return new;
end $$;

-- Existing events inherit the new ceiling. The transaction-local bypass is the
-- same trusted path used by the payment and package-maintenance migrations.
select set_config('eph.allow_commercial_write','on',false);
update public.events set max_file_size_bytes = 2147483648;
select set_config('eph.allow_commercial_write','off',false);

-- Fail loudly if a future edit accidentally reintroduces the old ceiling.
do $$
begin
  if position('2147483648' in pg_get_functiondef('public.assert_event_limits_within_caps()'::regprocedure)) = 0 then
    raise exception 'TWO_GB_FILE_CEILING_NOT_INSTALLED';
  end if;
end $$;
