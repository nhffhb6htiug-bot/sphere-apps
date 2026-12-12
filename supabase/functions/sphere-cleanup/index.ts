// sphere-cleanup — daily 180-day media retention + small ephemeral-data cleanup.
// Invoked by sphere_private.sp_cleanup_kick through pg_cron.
import { createClient } from "npm:@supabase/supabase-js@2";

Deno.serve(async (req: Request) => {
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const secret = req.headers.get("x-sphere-cleanup") || "";
  const { data: ok, error: authError } = await sb.rpc("sp_cleanup_auth", { p_secret: secret });
  if (authError || ok !== true) return new Response("Not allowed", { status: 401 });

  const errors: string[] = [];
  const { data: ephemeral, error: ephemeralError } = await sb.rpc("sp_cleanup_ephemeral_data");
  if (ephemeralError) errors.push("ephemeral: " + ephemeralError.message);

  const { data: rows, error: dueError } = await sb.rpc("sp_cleanup_due_media");
  if (dueError) return new Response(JSON.stringify({ error: dueError.message, ephemeral, errors }), {
    status: 500, headers: { "Content-Type": "application/json" },
  });

  const candidates = (rows || []) as { id:string|null; job_id:string; storage_path:string; bucket_id:string; file_kind:string }[];
  const byBucket = new Map<string, typeof candidates>();
  for (const row of candidates) {
    if (!row.storage_path || !["sphere-project","sphere-raw"].includes(row.bucket_id)) {
      errors.push("Skipped an invalid cleanup candidate.");
      continue;
    }
    const group = byBucket.get(row.bucket_id) || [];
    group.push(row);
    byBucket.set(row.bucket_id, group);
  }

  let objectsRemoved=0, projectFileRefsMarked=0, rawFileRefsRemoved=0;
  for (const [bucket, group] of byBucket) {
    for (let i=0; i<group.length; i+=500) {
      const batch=group.slice(i,i+500);
      const paths=[...new Set(batch.map(r=>r.storage_path))];
      const { error: removeError }=await sb.storage.from(bucket).remove(paths);
      if (removeError) { errors.push(bucket+": "+removeError.message); continue; }

      const projectIds=batch.map(r=>r.id).filter((id):id is string=>!!id);
      const rawFiles=batch.filter(r=>bucket==="sphere-raw").map(r=>({job_id:r.job_id,path:r.storage_path}));
      const { data: marked, error: markError }=await sb.rpc("sp_cleanup_mark_media",{
        p_project_file_ids:projectIds,p_raw_files:rawFiles,
      });
      if (markError) { errors.push("metadata: "+markError.message); continue; }
      objectsRemoved+=paths.length;
      projectFileRefsMarked+=Number(marked?.project_files_marked_removed||0);
      rawFileRefsRemoved+=Number(marked?.raw_file_refs_removed||0);
    }
  }

  return new Response(JSON.stringify({
    retention_days:180,candidates:candidates.length,objects_removed:objectsRemoved,
    project_file_refs_marked_removed:projectFileRefsMarked,raw_file_refs_removed:rawFileRefsRemoved,
    ephemeral,errors,
  }),{headers:{"Content-Type":"application/json","Connection":"keep-alive"}});
});
