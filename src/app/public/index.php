<?php
declare(strict_types=1);
require __DIR__ . '/../lib.php';
require __DIR__ . '/../ki.php';
require __DIR__ . '/../push.php';
header('X-Content-Type-Options: nosniff');
header('X-Frame-Options: DENY');
header('Referrer-Policy: same-origin');
header("Content-Security-Policy: default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:");
session_set_cookie_params(['httponly' => true, 'samesite' => 'Lax', 'lifetime' => 2592000]);
ini_set('session.gc_maxlifetime', '2592000');
session_save_path(cfg('data') . '/sessions');
session_start();
$_SESSION['csrf'] ??= bin2hex(random_bytes(24));
$a = (string)($_GET['a'] ?? '');

if ($a === '') {
    $v = filemtime(__DIR__ . '/app.js') . '-' . filemtime(__DIR__ . '/app.css');
    echo "<!DOCTYPE html><html lang=\"de\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no\">",
         "<meta name=\"csrf\" content=\"{$_SESSION['csrf']}\"><title>Haushaltsbuch</title>",
         "<link rel=\"icon\" href=\"favicon.svg\" type=\"image/svg+xml\"><link rel=\"apple-touch-icon\" href=\"apple-touch-icon.png\"><link rel=\"manifest\" href=\"manifest.json\">",
         "<meta name=\"apple-mobile-web-app-title\" content=\"Haushaltsbuch\"><meta name=\"theme-color\" content=\"#f4f5f2\" media=\"(prefers-color-scheme:light)\"><meta name=\"theme-color\" content=\"#0d1412\" media=\"(prefers-color-scheme:dark)\">",
         "<link rel=\"stylesheet\" href=\"app.css?v=$v\"></head>",
         "<body><div id=\"root\"></div><dialog id=\"dlg\"></dialog><script src=\"app.js?v=$v\"></script></body></html>";
    exit;
}

function out($d, int $code = 200): never { http_response_code($code); header('Content-Type: application/json; charset=utf-8'); echo json_encode($d, JSON_UNESCAPED_UNICODE); exit; }
function fail(string $m, int $code = 400): never { out(['error' => $m], $code); }
function str($v, int $max = 200): string { return mb_substr(trim(is_scalar($v) ? (string)$v : ''), 0, $max); }
function date_ok(string $d): bool { return preg_match('/^(\d{4})-(\d\d)-(\d\d)$/', $d, $m) && checkdate((int)$m[2], (int)$m[3], (int)$m[1]); }
function color($v): string { return preg_match('/^#[0-9a-f]{6}$/i', (string)$v) ? (string)$v : '#0f6b52'; }
function need_cat(int $id): int { if (!one('SELECT 1 FROM categories WHERE id=?', [$id])) fail('Kategorie fehlt'); return $id; }
function need_user(int $id): int { if (!one('SELECT 1 FROM users WHERE id=?', [$id])) fail('Person fehlt'); return $id; }

function expenses(string $where, array $p): array {
    $list = rows("SELECT * FROM expenses WHERE $where ORDER BY date DESC, id DESC LIMIT 2000", $p);
    if (!$list) return [];
    $ids = implode(',', array_map(fn($e) => (int)$e['id'], $list));
    $items = [];
    foreach (rows("SELECT * FROM items WHERE expense_id IN ($ids) ORDER BY id") as $i) $items[$i['expense_id']][] = $i;
    foreach ($list as &$e) $e['items'] = $items[$e['id']] ?? [];
    return $list;
}

try {
    $post = $_SERVER['REQUEST_METHOD'] === 'POST';
    if ($post && !hash_equals($_SESSION['csrf'], (string)($_SERVER['HTTP_X_CSRF'] ?? ''))) fail('Sitzung abgelaufen, bitte Seite neu laden', 403);
    $in = $post ? (json_decode((string)file_get_contents('php://input'), true) ?: []) : [];

    if ($a === 'login' && $post) {
        $u = one('SELECT * FROM users WHERE name=? AND active=1', [str($in['name'] ?? '')]);
        if (!$u || !password_verify((string)($in['pass'] ?? ''), $u['pass'])) { sleep(1); fail('Name oder Passwort falsch', 401); }
        session_regenerate_id(true);
        $_SESSION['uid'] = $u['id'];
        out(['ok' => true]);
    }
    $me = isset($_SESSION['uid']) ? one('SELECT id,name,admin,color,avatar FROM users WHERE id=? AND active=1', [$_SESSION['uid']]) : null;
    if (!$me) fail('Bitte anmelden', 401);
    $admin = (bool)$me['admin'];
    $write = ['logout','save','delete','upload','receipt_delete','receipt_retry','user_save','password','category_save','recurring_save','recurring_delete','settings'];
    if (in_array($a, $write, true) && !$post) fail('Falsche Anfrage', 405);

    switch ($a) {
    case 'logout': $_SESSION = []; session_destroy(); out(['ok' => true]);

    case 'data':
        $m = preg_match('/^\d{4}-(0[1-9]|1[0-2])$/', (string)($_GET['month'] ?? '')) ? $_GET['month'] : date('Y-m');
        book_recurring();
        $from = (new DateTime("$m-01"))->modify('-11 months')->format('Y-m-d');
        $hist = [];
        for ($i = 11; $i >= 0; $i--) $hist[(new DateTime("$m-01"))->modify("-$i months")->format('Y-m')] = 0;
        foreach (rows('SELECT substr(date,1,7) m, SUM(total) s FROM expenses WHERE date>=? AND date<=? GROUP BY m', [$from, "$m-31"]) as $r) $hist[$r['m']] = (int)$r['s'];
        $y = substr($m, 0, 4);
        out(['me' => $me, 'month' => $m, 'today' => date('Y-m-d'), 'history' => $hist,
             'year' => (int)one('SELECT COALESCE(SUM(total),0) s FROM expenses WHERE substr(date,1,4)=?', [$y])['s'],
             'merchants' => rows('SELECT merchant name, SUM(total) total, COUNT(*) n FROM expenses WHERE substr(date,1,4)=? GROUP BY lower(merchant) ORDER BY total DESC LIMIT 8', [$y]),
             'expenses' => expenses('date BETWEEN ? AND ?', ["$m-01", "$m-31"]),
             'users' => rows("SELECT id,CASE WHEN deleted=1 THEN substr(name,1,length(name)-length(id)-1)||' (gelöscht)' ELSE name END AS name,color,avatar,admin,active,deleted FROM users ORDER BY id"),
             'categories' => rows('SELECT * FROM categories ORDER BY COALESCE(parent,id), parent IS NOT NULL, id'),
             'recurring' => rows('SELECT * FROM recurring ORDER BY day'),
             'open' => (int)one("SELECT COUNT(*) n FROM receipts WHERE status<>'saved'")['n'],
             'push_key' => push_keys()['pub'],
             'settings' => ['engine' => setting('engine', 'tesseract'), 'model' => setting('model')]]);

    case 'search':
        $where = '1=1'; $p = [];
        if (($s = str($_GET['q'] ?? '')) !== '') { $where .= ' AND (merchant LIKE ? OR title LIKE ? OR note LIKE ? OR id IN (SELECT expense_id FROM items WHERE name LIKE ?))'; array_push($p, "%$s%", "%$s%", "%$s%", "%$s%"); }
        if ($c = (int)($_GET['cat'] ?? 0)) {
            $in_c = "SELECT id FROM categories WHERE id=$c OR parent=$c";
            $where .= " AND (category_id IN ($in_c) OR id IN (SELECT expense_id FROM items WHERE category_id IN ($in_c)))";
        }
        if ($u = (int)($_GET['user'] ?? 0)) { $where .= ' AND paid_by=?'; $p[] = $u; }
        foreach (['from' => '>=', 'to' => '<='] as $k => $op) if (date_ok((string)($_GET[$k] ?? ''))) { $where .= " AND date $op ?"; $p[] = $_GET[$k]; }
        out(expenses($where, $p));

    case 'guess': out(['category_id' => guess_category(str($_GET['name'] ?? ''), true)]);

    case 'prices':
        out(rows('SELECT e.date, e.merchant, i.price, i.qty FROM items i JOIN expenses e ON e.id=i.expense_id WHERE lower(i.name)=lower(?) ORDER BY e.date DESC LIMIT 30', [str($_GET['name'] ?? '')]));

    case 'save':
        $id = (int)($in['id'] ?? 0);
        $date = str($in['date'] ?? ''); $merchant = str($in['merchant'] ?? '', 80); $total = (int)($in['total'] ?? 0);
        if (!date_ok($date)) fail('Datum fehlt');
        if ($merchant === '') fail('Bitte angeben, wo gekauft wurde');
        if ($total === 0 || abs($total) > 100000000) fail('Bitte einen Betrag eingeben');
        $paid = need_user((int)($in['paid_by'] ?? $me['id'])); $cat = need_cat((int)($in['category_id'] ?? 0));
        $rid = (int)($in['receipt_id'] ?? 0) ?: null;
        if (!$id && empty($in['force']) && one('SELECT 1 FROM expenses WHERE date=? AND total=? AND lower(merchant)=lower(?)', [$date, $total, $merchant]))
            out(['duplicate' => true]);
        $items = [];
        foreach (array_slice((array)($in['items'] ?? []), 0, 300) as $i) {
            if (str($i['name'] ?? '') === '') continue;
            $items[] = [str($i['name'], 100), (float)($i['qty'] ?? 1) ?: 1, (int)($i['price'] ?? 0), need_cat((int)($i['category_id'] ?? $cat))];
        }
        db()->beginTransaction();
        $f = [$date, $merchant, str($in['title'] ?? ''), $total, $paid, $cat, str($in['payment'] ?? '', 40), str($in['note'] ?? '', 1000), $rid];
        if ($id) {
            q('UPDATE expenses SET date=?,merchant=?,title=?,total=?,paid_by=?,category_id=?,payment=?,note=?,receipt_id=? WHERE id=?', [...$f, $id]);
            q('DELETE FROM items WHERE expense_id=?', [$id]);
        } else {
            q('INSERT INTO expenses(date,merchant,title,total,paid_by,category_id,payment,note,receipt_id) VALUES(?,?,?,?,?,?,?,?,?)', $f);
            $id = (int)db()->lastInsertId();
        }
        foreach ($items as $i) { q('INSERT INTO items(expense_id,name,qty,price,category_id) VALUES(?,?,?,?,?)', [$id, ...$i]); learn('i:' . norm($i[0]), $i[3]); }
        learn('m:' . norm($merchant), $cat);
        if ($rid) q("UPDATE receipts SET status='saved' WHERE id=?", [$rid]);
        if (!empty($in['monthly'])) {
            $day = (int)substr($date, 8);
            $next = month_day((new DateTime(substr($date, 0, 7) . '-01'))->modify('+1 month')->format('Y-m'), $day);
            q('INSERT INTO recurring(merchant,total,category_id,paid_by,day,next) VALUES(?,?,?,?,?,?)', [$merchant, $total, $cat, $paid, $day, $next]);
        }
        db()->commit();
        out(['ok' => true, 'id' => $id]);

    case 'delete':
        $id = (int)($in['id'] ?? 0);
        q("UPDATE receipts SET status='ready' WHERE status='saved' AND result IS NOT NULL AND id IN (SELECT receipt_id FROM expenses WHERE id=?)", [$id]);
        q('DELETE FROM expenses WHERE id=?', [$id]); out(['ok' => true]);

    case 'upload':
        $types = ['image/jpeg' => 'jpg', 'image/png' => 'png', 'image/webp' => 'webp', 'application/pdf' => 'pdf'];
        $res = [];
        $files = $_FILES['files'] ?? null;
        if (!$files) fail('Keine Datei empfangen (zu groß?)');
        foreach ((array)$files['tmp_name'] as $i => $t) {
            $name = (string)$files['name'][$i];
            if ($files['error'][$i] !== UPLOAD_ERR_OK || !is_uploaded_file($t)) { $res[] = "$name: Upload fehlgeschlagen (max. 20 MB)"; continue; }
            $mime = (string)(new finfo(FILEINFO_MIME_TYPE))->file($t);
            if (!isset($types[$mime])) { $res[] = "$name: nur JPG, PNG, WEBP oder PDF"; continue; }
            if ($mime !== 'application/pdf') { $s = getimagesize($t); if (!$s || $s[0] * $s[1] > 50000000) { $res[] = "$name: Bild ungültig oder zu groß"; continue; } }
            $hash = hash_file('sha256', $t);
            if (one('SELECT 1 FROM receipts WHERE hash=?', [$hash])) { $res[] = "$name: dieser Bon wurde schon hochgeladen"; continue; }
            $file = bin2hex(random_bytes(16)) . '.' . $types[$mime];
            if (!move_uploaded_file($t, cfg('data') . "/uploads/$file")) fail('Speichern fehlgeschlagen', 500);
            if ($mime !== 'application/pdf') {
                // große Handyfotos verkleinern, spart Platz auf der Platte und in den Backups
                $p = escapeshellarg(cfg('data') . "/uploads/$file");
                exec("timeout 60 convert $p -auto-orient -resize '2400x2400>' -quality 92 $p 2>/dev/null");
            }
            q('INSERT INTO receipts(file,mime,hash,user_id) VALUES(?,?,?,?)', [$file, $mime, $hash, $me['id']]);
        }
        out(['problems' => $res]);

    case 'receipts':
        $list = rows("SELECT id,mime,status,result,error,user_id,created FROM receipts ORDER BY status='saved', id DESC LIMIT 100");
        [$id, $start] = explode(':', setting('ki_run', '0:0')) + [1 => '0'];
        $last = (int)setting('ki_seconds');
        foreach ($list as &$r) {
            $r['result'] = $r['result'] ? json_decode($r['result'], true) : null;
            if ($r['status'] === 'processing' && $r['id'] == $id)
                $r['ki'] = ['since' => intdiv(time() - (int)$start, 60), 'usual' => $last ? max(1, (int)round($last / 60)) : null];
        }
        out($list);

    case 'receipt_file':
        $r = one('SELECT * FROM receipts WHERE id=?', [(int)($_GET['id'] ?? 0)]) ?? fail('Nicht gefunden', 404);
        header('Content-Type: ' . $r['mime']);
        header('Content-Disposition: inline');
        header("Content-Security-Policy: default-src 'none'; img-src 'self'; style-src 'unsafe-inline'");
        readfile(cfg('data') . '/uploads/' . $r['file']); exit;

    case 'receipt_delete':
        $r = one('SELECT * FROM receipts WHERE id=?', [(int)($in['id'] ?? 0)]) ?? fail('Nicht gefunden', 404);
        q('DELETE FROM receipts WHERE id=?', [$r['id']]);
        @unlink(cfg('data') . '/uploads/' . $r['file']);
        out(['ok' => true]);

    case 'receipt_retry': q("UPDATE receipts SET status='queued', error=NULL WHERE id=? AND status<>'saved'", [(int)($in['id'] ?? 0)]); out(['ok' => true]);

    case 'password':
        if (mb_strlen((string)($in['pass'] ?? '')) < 8) fail('Mindestens 8 Zeichen');
        q('UPDATE users SET pass=? WHERE id=?', [password_hash($in['pass'], PASSWORD_DEFAULT), $me['id']]);
        out(['ok' => true]);

    case 'user_save':
        if (!$admin) fail('Nur für Admin', 403);
        $id = (int)($in['id'] ?? 0); $name = str($in['name'] ?? '', 40); $pass = (string)($in['pass'] ?? '');
        if ($name === '') fail('Name fehlt');
        if ($id && !one('SELECT 1 FROM users WHERE id=? AND deleted=0', [$id])) fail('Person fehlt');
        if ((!$id || $pass !== '') && mb_strlen($pass) < 8) fail('Passwort: mindestens 8 Zeichen');
        if (one('SELECT 1 FROM users WHERE name=? AND id<>?', [$name, $id])) fail('Name ist schon vergeben');
        $f = [$name, color($in['color'] ?? ''), str($in['avatar'] ?? '🙂', 8), empty($in['active']) && $id && $id !== $me['id'] ? 0 : 1];
        if ($id) { q('UPDATE users SET name=?,color=?,avatar=?,active=? WHERE id=?', [...$f, $id]); if ($pass !== '') q('UPDATE users SET pass=? WHERE id=?', [password_hash($pass, PASSWORD_DEFAULT), $id]); }
        else q('INSERT INTO users(name,color,avatar,active,pass) VALUES(?,?,?,?,?)', [...$f, password_hash($pass, PASSWORD_DEFAULT)]);
        out(['ok' => true]);

    case 'user_delete':
        if (!$admin || !$post) fail('Nur für Admin', 403);
        $id = (int)($in['id'] ?? 0);
        if ($id === (int)$me['id']) fail('Du kannst dich nicht selbst löschen');
        if (!one('SELECT 1 FROM users WHERE id=? AND deleted=0', [$id])) fail('Person fehlt');
        q('DELETE FROM recurring WHERE paid_by=?', [$id]);
        q('DELETE FROM push WHERE user_id=?', [$id]);
        // Mit Ausgaben nur ausblenden, damit die Summen stimmen; der Name wird wieder frei
        if (one('SELECT 1 FROM expenses WHERE paid_by=?', [$id])) q("UPDATE users SET deleted=1, active=0, admin=0, pass='', name=name||'#'||id WHERE id=?", [$id]);
        else q('DELETE FROM users WHERE id=?', [$id]);
        out(['ok' => true]);

    case 'push_subscribe':
        $url = str($in['endpoint'] ?? '', 1000);
        if (!$post || !push_endpoint_ok($url)) fail('Dieser Browser wird nicht unterstützt');
        q('INSERT INTO push(endpoint,user_id) VALUES(?,?) ON CONFLICT(endpoint) DO UPDATE SET user_id=excluded.user_id', [$url, $me['id']]);
        out(['ok' => true]);

    case 'push_unsubscribe':
        if ($post) q('DELETE FROM push WHERE endpoint=?', [str($in['endpoint'] ?? '', 1000)]);
        out(['ok' => true]);

    case 'push_test': out(['sent' => $post ? push_send((int)$me['id']) : 0]);

    case 'category_save':
        if (!$admin) fail('Nur für Admin', 403);
        $name = str($in['name'] ?? '', 40); if ($name === '') fail('Name fehlt');
        $parent = (int)($in['parent'] ?? 0) ?: null;
        $p = $parent ? (one('SELECT * FROM categories WHERE id=? AND parent IS NULL', [$parent]) ?? fail('Oberkategorie fehlt')) : null;
        if (one('SELECT 1 FROM categories WHERE name=? AND parent IS ?', [$name, $parent])) fail('Gibt es schon');
        q('INSERT INTO categories(name,parent,color,icon) VALUES(?,?,?,?)', [$name, $parent, $p['color'] ?? color($in['color'] ?? ''), str($in['icon'] ?? '', 8) ?: ($p['icon'] ?? '🏷️')]);
        out(['ok' => true]);

    case 'recurring_save':
        $m = str($in['merchant'] ?? '', 80); $t = (int)($in['total'] ?? 0); $day = max(1, min(31, (int)($in['day'] ?? 1)));
        if ($m === '' || !$t) fail('Empfänger und Betrag nötig');
        $next = month_day(date('Y-m'), $day);
        if ($next < date('Y-m-d')) $next = month_day((new DateTime(date('Y-m-01')))->modify('+1 month')->format('Y-m'), $day);
        q('INSERT INTO recurring(merchant,total,category_id,paid_by,day,next) VALUES(?,?,?,?,?,?)', [$m, $t, need_cat((int)($in['category_id'] ?? 0)), need_user((int)($in['paid_by'] ?? 0)), $day, $next]);
        book_recurring();
        out(['ok' => true]);

    case 'recurring_delete': q('DELETE FROM recurring WHERE id=?', [(int)($in['id'] ?? 0)]); out(['ok' => true]);

    case 'ki':
        if (!$admin) fail('Nur für Admin', 403);
        out(ki_status());

    case 'ki_install':
        if (!$admin || !$post) fail('Nur für Admin', 403);
        touch(cfg('data') . '/ki.request');
        out(['ok' => true]);

    case 'ki_pull':
        if (!$admin || !$post) fail('Nur für Admin', 403);
        $m = str($in['model'] ?? '', 80);
        if (!ki_valid($m)) fail('Ungültiger Modellname');
        $k = ki_status();
        if (!$k['running']) fail('Ollama läuft nicht');
        if ($k['pull'] && empty($k['pull']['done'])) fail('Es läuft schon ein Download');
        $need = (KI_MODELS[$m][0] ?? 4.5) + 0.5;
        if ($k['disk'] < $need * 1e9) fail('Zu wenig Speicherplatz: nötig sind rund ' . str_replace('.', ',', (string)$need) . ' GB. Auf dem Proxmox-Host: pct resize <CT-ID> rootfs +6G');
        ki_progress(['model' => $m, 'percent' => 0, 'status' => 'wartet']);
        file_put_contents(cfg('data') . '/pull.request', $m);
        out(['ok' => true]);

    case 'ki_delete':
        if (!$admin || !$post) fail('Nur für Admin', 403);
        $m = str($in['model'] ?? '', 80);
        if (!ki_valid($m) || ki_http('DELETE', '/api/delete', ['model' => $m]) === null) fail('Löschen fehlgeschlagen');
        if (setting('model') === $m) { set_setting('engine', 'tesseract'); set_setting('model', ''); }
        out(['ok' => true]);

    case 'ki_use':
        if (!$admin || !$post) fail('Nur für Admin', 403);
        $m = str($in['model'] ?? '', 80);
        if ($m !== '' && !in_array($m, array_column(ki_status()['models'], 'name'), true)) fail('Modell ist nicht geladen');
        set_setting('engine', $m === '' ? 'tesseract' : 'ollama');
        set_setting('model', $m);
        out(['ok' => true]);

    case 'csv':
        $y = preg_match('/^\d{4}(-\d\d)?$/', (string)($_GET['period'] ?? '')) ? $_GET['period'] : date('Y');
        header('Content-Type: text/csv; charset=utf-8');
        header("Content-Disposition: attachment; filename=haushaltsbuch-$y.csv");
        $o = fopen('php://output', 'w'); fwrite($o, "\xEF\xBB\xBF");
        $safe = fn($s) => preg_match('/^[=+\-@\t\r]/', (string)$s) ? "'$s" : $s;
        fputcsv($o, ['Datum','Händler','Titel','Position','Menge','Betrag','Kategorie','Bezahlt von','Zahlungsart','Notiz'], ';', '"', '');
        $cats = array_column(rows('SELECT id,name FROM categories'), 'name', 'id');
        $users = array_column(rows("SELECT id,CASE WHEN deleted=1 THEN substr(name,1,length(name)-length(id)-1)||' (gelöscht)' ELSE name END AS name FROM users"), 'name', 'id');
        foreach (array_reverse(expenses('date LIKE ?', ["$y%"])) as $e) {
            $line = fn($pos, $qty, $c, $cat) => fputcsv($o, [date('d.m.Y', strtotime($e['date'])), $safe($e['merchant']), $safe($e['title']), $safe($pos), $qty,
                number_format($c / 100, 2, ',', ''), $cats[$cat] ?? '', $users[$e['paid_by']] ?? '', $safe($e['payment']), $safe($e['note'])], ';', '"', '');
            foreach ($e['items'] as $i) $line($i['name'], $i['qty'], $i['price'], $i['category_id']);
            $rest = $e['total'] - array_sum(array_column($e['items'], 'price'));
            if (!$e['items'] || $rest) $line($e['items'] ? 'Rest' : '', '', $rest, $e['category_id']);
        }
        exit;

    default: fail('Unbekannt', 404);
    }
} catch (Throwable $e) {
    error_log((string)$e);
    fail('Interner Fehler, Details im Log', 500);
}
