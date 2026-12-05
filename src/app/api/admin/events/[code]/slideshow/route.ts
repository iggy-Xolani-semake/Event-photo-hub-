import { NextResponse } from "next/server";
import { createSupabaseAdminClient } from "@/lib/supabase/admin";
import { createSupabaseServerClient } from "@/lib/supabase/server";
import { isApprovedAdminEmail, isApprovedAdminUser } from "@/lib/auth/adminAllowlist";
import { createPresignedSlideshowUrl } from "@/lib/storage/signUpload";
import { isValidEventCodeFormat } from "@/lib/eventCode";
import type { Event, Photo } from "@/types/database";

interface SlideshowSourcePhoto extends Pick<
  Photo,
  "id" | "storage_path" | "gallery_path" | "original_filename" | "mime_type" | "is_favourite"
> {}

export const dynamic = "force-dynamic";

export async function GET(
  _request: Request,
  { params }: { params: Promise<{ code: string }> }
) {
  const { code } = await params;
  const eventCode = code.toUpperCase();
  if (!isValidEventCodeFormat(eventCode)) {
    return NextResponse.json({ error: "Event not found." }, { status: 404 });
  }

  const session = await createSupabaseServerClient();
  const { data: { user }, error: authError } = await session.auth.getUser();
  if (authError || !isApprovedAdminUser(user) || !isApprovedAdminEmail(user?.email)) {
    return NextResponse.json({ error: "Not found." }, { status: 404 });
  }

  const admin = createSupabaseAdminClient();
  const { data: event, error: eventError } = await admin
    .from("events")
    .select("id, upload_limit")
    .eq("event_code", eventCode)
    .maybeSingle<Pick<Event, "id" | "upload_limit">>();
  if (eventError) {
    console.error("slideshow refresh event fetch failed:", eventError);
    return NextResponse.json({ error: "Could not load slideshow media." }, { status: 500 });
  }
  if (!event) return NextResponse.json({ error: "Event not found." }, { status: 404 });

  const { data: photos, error: photosError } = await admin
    .from("photos")
    .select("id, storage_path, gallery_path, original_filename, mime_type, is_favourite")
    .eq("event_id", event.id)
    .eq("status", "ready")
    .eq("is_hidden", false)
    .order("uploaded_at", { ascending: false })
    .limit(event.upload_limit)
    .returns<SlideshowSourcePhoto[]>();
  if (photosError) {
    console.error("slideshow refresh photo fetch failed:", photosError);
    return NextResponse.json({ error: "Could not load slideshow media." }, { status: 500 });
  }

  const slideshowPhotos = await Promise.all(
    (photos ?? []).map(async (photo) => {
      const browserSupportsOriginal = !["image/heic", "image/heif"].includes(
        photo.mime_type.toLowerCase()
      );
      const usesOriginal = browserSupportsOriginal || !photo.gallery_path;
      return {
        id: photo.id,
        url: await createPresignedSlideshowUrl(
          usesOriginal ? photo.storage_path : photo.gallery_path!
        ),
        filename: photo.original_filename,
        mimeType: photo.mime_type,
        isFavourite: photo.is_favourite,
        usesOriginal,
      };
    })
  );

  return NextResponse.json(
    { photos: slideshowPhotos },
    { headers: { "Cache-Control": "no-store, max-age=0" } }
  );
}
