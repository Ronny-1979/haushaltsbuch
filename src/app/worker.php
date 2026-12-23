<?php
require __DIR__ . '/lib.php';
require __DIR__ . '/ocr.php';
require __DIR__ . '/push.php';
$once = in_array('--once', $argv, true);
q("UPDATE receipts SET status='queued' WHERE status='processing'");
$last = '';
while (true) {
    try {
        if ($last !== date('Y-m-d')) { book_recurring(); $last = date('Y-m-d'); }
        $rec = one("SELECT * FROM receipts WHERE status='queued' ORDER BY id LIMIT 1");
        if ($rec) {
            q("UPDATE receipts SET status='processing' WHERE id=?", [$rec['id']]);
            try {
                q("UPDATE receipts SET status='ready', result=?, error=NULL WHERE id=?", [json_encode(process_receipt($rec), JSON_UNESCAPED_UNICODE), $rec['id']]);
            } catch (Throwable $e) {
                error_log('Bon ' . $rec['id'] . ': ' . $e->getMessage());
                q("UPDATE receipts SET status='error', error=? WHERE id=?", [$e->getMessage(), $rec['id']]);
            }
            try { push_send((int)$rec['user_id']); } catch (Throwable $e) { error_log($e->getMessage()); }
            continue;
        }
    } catch (Throwable $e) { error_log($e->getMessage()); }
    if ($once) break;
    sleep(3);
}
