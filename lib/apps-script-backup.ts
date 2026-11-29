import { buildAppsScriptBackupManifest, buildBackupSheetPage } from './backup';
import { createAdminClient } from './supabase/admin';

export const BACKUP_PAGE_SIZE = 400;

export async function beginAppsScriptBackup(triggeredBy = 'apps-script') {
  const admin = createAdminClient();
  const staleBefore = new Date(Date.now() - 2 * 60 * 60 * 1000).toISOString();
  const { data: stale, error: staleError } = await admin.from('backup_runs').select('id').eq('status', 'running').lt('started_at', staleBefore);
  if (staleError) throw staleError;
  const staleIds = (stale || []).map((run: any) => run.id);
  if (staleIds.length) {
    const { error: deleteError } = await admin.from('backup_snapshot_chunks').delete().in('run_id', staleIds);
    if (deleteError) throw deleteError;
    const { error: expireError } = await admin.from('backup_runs').update({ status: 'failed', completed_at: new Date().toISOString(), message: 'Snapshot expired before completion.' }).in('id', staleIds);
    if (expireError) throw expireError;
  }
  const { data: run, error } = await admin.from('backup_runs').insert({ triggered_by: triggeredBy }).select('id').single();
  if (error) throw error;
  try {
    const { manifest, dashboardValues } = await buildAppsScriptBackupManifest(admin, BACKUP_PAGE_SIZE);
    const { error: manifestError } = await admin.from('backup_snapshot_chunks').insert({
      run_id: run.id, sheet_name: '__manifest__', chunk_index: 0,
      headers: ['manifest'], rows: { sheets: manifest, dashboardValues }, total_rows: manifest.length,
    });
    if (manifestError) throw manifestError;
    return { runId: run.id, sheets: manifest };
  } catch (error: any) {
    await admin.from('backup_runs').update({ status: 'failed', completed_at: new Date().toISOString(), message: error.message || String(error) }).eq('id', run.id);
    await admin.from('backup_snapshot_chunks').delete().eq('run_id', run.id);
    throw error;
  }
}

export async function readAppsScriptBackupChunk(runId: number, sheet: string, chunkIndex: number) {
  if (!Number.isSafeInteger(runId) || runId < 1 || !Number.isInteger(chunkIndex) || chunkIndex < 0) throw new Error('Invalid snapshot page.');
  const admin = createAdminClient();
  const { data: run, error: runError } = await admin.from('backup_runs').select('status').eq('id', runId).single();
  if (runError || run?.status !== 'running') throw new Error('Snapshot is not active.');

  const { data: manifestRow, error: manifestError } = await admin.from('backup_snapshot_chunks')
    .select('rows').eq('run_id', runId).eq('sheet_name', '__manifest__').eq('chunk_index', 0).single();
  if (manifestError) throw manifestError;
  const snapshot = manifestRow.rows;
  const sheetInfo = snapshot?.sheets?.find((item: any) => item.name === sheet);
  if (!sheetInfo || chunkIndex >= sheetInfo.chunks) throw new Error('Unknown backup sheet or page.');

  // A retry returns the captured page instead of reading live data again.
  const { data: existing, error: existingError } = await admin.from('backup_snapshot_chunks')
    .select('headers,rows,total_rows').eq('run_id', runId).eq('sheet_name', sheet).eq('chunk_index', chunkIndex).maybeSingle();
  if (existingError) throw existingError;
  if (existing) return { runId, sheet, chunkIndex, headers: existing.headers, rows: existing.rows, totalRows: existing.total_rows };

  const offset = chunkIndex * BACKUP_PAGE_SIZE;
  const page = await buildBackupSheetPage(admin, sheet, offset, BACKUP_PAGE_SIZE, snapshot.dashboardValues);
  const rows = page.map((row: any[]) => Array.from({ length: sheetInfo.headers.length }, (_, column) => row[column] ?? ''));
  const { error: saveError } = await admin.from('backup_snapshot_chunks').insert({
    run_id: runId, sheet_name: sheet, chunk_index: chunkIndex,
    headers: sheetInfo.headers, rows, total_rows: sheetInfo.totalRows,
  });
  if (saveError) throw saveError;
  return { runId, sheet, chunkIndex, headers: sheetInfo.headers, rows, totalRows: sheetInfo.totalRows };
}

export async function finishAppsScriptBackup(input: { runId: number; success: boolean; leads: number; logs: number; message?: string }) {
  const admin = createAdminClient();
  const completedAt = new Date().toISOString();
  const { data: updated, error } = await admin.from('backup_runs').update({
    status: input.success ? 'success' : 'failed', completed_at: completedAt,
    leads_count: Math.max(0, input.leads || 0), calls_count: Math.max(0, input.logs || 0),
    message: input.message || (input.success ? 'Apps Script wrote the full snapshot to Google Sheets.' : 'Apps Script backup failed.'),
  }).eq('id', input.runId).eq('status', 'running').select('id');
  if (error) throw error;
  if (!updated?.length) throw new Error('Snapshot is not active or was already completed.');
  await admin.from('backup_snapshot_chunks').delete().eq('run_id', input.runId);
  return { ok: input.success, completedAt };
}
