-- 0031 — first-class event videos
-- Videos use the existing photos table and R2 pipeline, but skip image processing.

create or replace function public.insert_guest_photo(
  p_event_code text, p_storage_path text, p_original_filename text,
  p_file_size bigint, p_mime_type text, p_guest_session_token text,
  p_width integer default null, p_height integer default null
) returns table (photo_id uuid)
language plpgsql security definer set search_path = public
as $$
declare
  v_event public.events%rowtype; v_session public.guest_sessions%rowtype;
  v_new_id uuid; v_mime text := lower(p_mime_type);
  v_allowed_mimes text[] := array['image/jpeg','image/png','image/webp','image/heic','image/heif','video/mp4','video/quicktime','video/webm'];
begin
  select * into v_event from public.events where event_code = p_event_code for update;
  if not found then raise exception 'EVENT_NOT_FOUND'; end if;
  if v_event.status <> 'active' then raise exception 'EVENT_NOT_ACCEPTING_UPLOADS'; end if;
  if v_event.uploads_close_at <= now() then raise exception 'EVENT_UPLOADS_EXPIRED'; end if;
  if v_event.photo_count >= v_event.upload_limit then raise exception 'EVENT_UPLOAD_LIMIT_REACHED'; end if;
  select * into v_session from public.guest_sessions where session_token = p_guest_session_token and event_id = v_event.id for update;
  if not found then raise exception 'GUEST_SESSION_NOT_FOUND'; end if;
  if v_session.upload_count >= v_event.guest_photo_limit then raise exception 'GUEST_UPLOAD_LIMIT_REACHED'; end if;
  if p_file_size <= 0 or p_file_size > v_event.max_file_size_bytes then raise exception 'FILE_TOO_LARGE'; end if;
  if not (v_mime = any(v_allowed_mimes)) then raise exception 'UNSUPPORTED_FILE_TYPE'; end if;
  if p_storage_path !~ ('^events/' || p_event_code || '/original/[^/]+\.(jpg|jpeg|png|heic|heif|mp4|mov|webm)$') then raise exception 'INVALID_STORAGE_PATH'; end if;
  insert into public.photos (event_id, storage_path, original_filename, file_size, mime_type, guest_session_id, width, height, status)
  values (v_event.id, p_storage_path, p_original_filename, p_file_size, v_mime, v_session.id, p_width, p_height, case when v_mime like 'video/%' then 'ready'::public.photo_status else 'processing'::public.photo_status end)
  returning id into v_new_id;
  update public.guest_sessions set upload_count = upload_count + 1, last_seen_at = now() where id = v_session.id;
  return query select v_new_id;
end;
$$;

grant execute on function public.insert_guest_photo(text,text,text,bigint,text,text,integer,integer) to anon, authenticated;
