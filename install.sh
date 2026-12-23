#!/usr/bin/env bash
# Haushaltsbuch – Installation / Update:  bash install.sh      Entfernen:  bash install.sh --uninstall
set -Eeuo pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8; unset LANGUAGE   # keine locale-Warnungen
APP=/opt/haushaltsbuch; DATA=/var/lib/haushaltsbuch; ETC=/etc/haushaltsbuch; BACKUPS=/var/backups/haushaltsbuch; LOGDIR=/var/log/haushaltsbuch
LOG=$LOGDIR/install.log
say()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mHinweis: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }
ask()  { local q=$1 def=${2:-} a=""; if [ -r /dev/tty ] && [ -z "${HB_AUTO:-}" ]; then read -rp "$q${def:+ [$def]}: " a </dev/tty || true; fi; printf '%s' "${a:-$def}"; }

[ "$(id -u)" = 0 ] || die "Bitte als root ausführen (sudo bash install.sh)."

uninstall() {
  [ "$(ask 'Haushaltsbuch wirklich entfernen? (j/N)' "${HB_YES:-N}")" = j ] || exit 0
  systemctl disable --now haushaltsbuch-worker.service haushaltsbuch-backup.timer haushaltsbuch-ki.path haushaltsbuch-pull.path 2>/dev/null || true
  rm -f /etc/systemd/system/haushaltsbuch-{worker.service,backup.service,backup.timer} /etc/nginx/sites-enabled/haushaltsbuch \
        /etc/nginx/sites-available/haushaltsbuch /etc/php/*/fpm/pool.d/haushaltsbuch.conf /etc/logrotate.d/haushaltsbuch /usr/local/bin/haushaltsbuch \
        /etc/systemd/system/haushaltsbuch-{ki,pull}.{path,service} /usr/local/sbin/haushaltsbuch-ki
  systemctl daemon-reload || true
  systemctl reload nginx 2>/dev/null || true
  for s in /etc/php/*/fpm; do v=${s#/etc/php/}; systemctl restart "php${v%/fpm}-fpm" 2>/dev/null || true; done
  rm -rf "$APP"
  if [ "$(ask 'Auch ALLE Daten und Bons löschen? (j/N)' N)" = j ]; then rm -rf "$DATA" "$ETC"; userdel haushaltsbuch 2>/dev/null || true; else warn "Daten bleiben in $DATA"; fi
  echo "Entfernt. Backups bleiben in $BACKUPS. nginx, PHP und Ollama wurden nicht deinstalliert."
  exit 0
}
case "${1:-}" in --uninstall) uninstall ;; "") ;; *) die "Unbekannte Option $1" ;; esac

mkdir -p "$LOGDIR"; exec > >(tee -a "$LOG") 2>&1
trap 'die "Abbruch in Zeile $LINENO. Details: $LOG"' ERR
echo "--- $(date) ---"

say "System prüfen"
. /etc/os-release
case "$ID:$VERSION_ID" in debian:12|debian:13|ubuntu:24.04) ;; *) [ -n "${HB_FORCE:-}" ] || die "Unterstützt: Debian 12/13, Ubuntu 24.04 (gefunden: $PRETTY_NAME)";; esac
command -v systemctl >/dev/null || die "systemd wird benötigt."
RAM=$(awk '/MemTotal/{print int($2/1024/1024+0.5)}' /proc/meminfo)
FREE=$(df -BG --output=avail /var | tail -1 | tr -dc 0-9)
GPU="keine gefunden"; if command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1; then GPU=NVIDIA; elif [ -e /dev/kfd ]; then GPU=AMD; fi
echo "$PRETTY_NAME, RAM: ${RAM} GB, frei: ${FREE} GB, Grafikkarte: $GPU"
[ "$FREE" -ge 2 ] || die "Mindestens 2 GB freier Speicher nötig."

OLD=0; PORT_DEF=8080
if [ -f "$ETC/install.env" ]; then OLD=1; . "$ETC/install.env"; PORT_DEF=$PORT; fi

say "Pakete installieren"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q --no-install-recommends nginx php-fpm php-cli php-sqlite3 php-mbstring tesseract-ocr tesseract-ocr-deu \
  imagemagick poppler-utils sqlite3 curl ca-certificates iproute2 logrotate

PORT=${HB_PORT:-$(ask "Port der Weboberfläche" "$PORT_DEF")}
[[ $PORT =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "Ungültiger Port."
if { [ "$OLD" = 0 ] || [ "$PORT" != "$PORT_DEF" ]; } && [ "$PORT" != 80 ] && ss -ltnH "sport = :$PORT" | grep -q .; then die "Port $PORT ist schon belegt."; fi

if [ "$OLD" = 1 ] && [ -x /usr/local/bin/haushaltsbuch ]; then say "Backup vor dem Update"; /usr/local/bin/haushaltsbuch backup; fi

say "Dateien anlegen"
id haushaltsbuch >/dev/null 2>&1 || useradd --system --home-dir "$DATA" --shell /usr/sbin/nologin haushaltsbuch
mkdir -p "$APP/public" "$DATA/uploads" "$DATA/sessions" "$ETC" "$BACKUPS"
cat > "$APP/lib.php" <<'__HB_ENDE__'
<?php
declare(strict_types=1);
const APP_VERSION = '1.0.0';

function cfg(string $k): string {
    static $c = null;
    if ($c === null) $c = parse_ini_file(getenv('HB_CONFIG') ?: '/etc/haushaltsbuch/config.ini') ?: [];
    return (string)($c[$k] ?? '');
}
function db(): PDO {
    static $db = null;
    if ($db) return $db;
    $db = new PDO('sqlite:' . cfg('data') . '/haushaltsbuch.sqlite');
    $db->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
    $db->setAttribute(PDO::ATTR_DEFAULT_FETCH_MODE, PDO::FETCH_ASSOC);
    $db->exec('PRAGMA busy_timeout=10000; PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON');
    return $db;
}
function q(string $sql, array $p = []): PDOStatement { $s = db()->prepare($sql); $s->execute($p); return $s; }
function one(string $sql, array $p = []): ?array { return q($sql, $p)->fetch() ?: null; }
function rows(string $sql, array $p = []): array { return q($sql, $p)->fetchAll(); }
function setting(string $k, string $def = ''): string { return one('SELECT v FROM settings WHERE k=?', [$k])['v'] ?? $def; }
function set_setting(string $k, string $v): void { q('INSERT INTO settings(k,v) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v', [$k, $v]); }

function migrate(): void {
    db()->exec("
    CREATE TABLE IF NOT EXISTS users(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE, pass TEXT NOT NULL,
      color TEXT NOT NULL DEFAULT '#0f6b52', avatar TEXT NOT NULL DEFAULT '🙂', admin INTEGER NOT NULL DEFAULT 0, active INTEGER NOT NULL DEFAULT 1);
    CREATE TABLE IF NOT EXISTS categories(id INTEGER PRIMARY KEY, name TEXT NOT NULL, parent INTEGER REFERENCES categories(id), color TEXT NOT NULL, icon TEXT NOT NULL,
      UNIQUE(name, parent));
    CREATE TABLE IF NOT EXISTS receipts(id INTEGER PRIMARY KEY, file TEXT NOT NULL, mime TEXT NOT NULL, hash TEXT NOT NULL, user_id INTEGER NOT NULL,
      status TEXT NOT NULL DEFAULT 'queued', result TEXT, error TEXT, created TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
    CREATE TABLE IF NOT EXISTS expenses(id INTEGER PRIMARY KEY, date TEXT NOT NULL, merchant TEXT NOT NULL, title TEXT NOT NULL DEFAULT '',
      total INTEGER NOT NULL, paid_by INTEGER NOT NULL REFERENCES users(id), category_id INTEGER NOT NULL REFERENCES categories(id),
      payment TEXT NOT NULL DEFAULT '', note TEXT NOT NULL DEFAULT '', receipt_id INTEGER REFERENCES receipts(id) ON DELETE SET NULL, recurring_id INTEGER);
    CREATE INDEX IF NOT EXISTS ix_exp_date ON expenses(date);
    CREATE TABLE IF NOT EXISTS items(id INTEGER PRIMARY KEY, expense_id INTEGER NOT NULL REFERENCES expenses(id) ON DELETE CASCADE,
      name TEXT NOT NULL, qty REAL NOT NULL DEFAULT 1, price INTEGER NOT NULL, category_id INTEGER NOT NULL REFERENCES categories(id));
    CREATE TABLE IF NOT EXISTS recurring(id INTEGER PRIMARY KEY, merchant TEXT NOT NULL, total INTEGER NOT NULL, category_id INTEGER NOT NULL,
      paid_by INTEGER NOT NULL, day INTEGER NOT NULL, next TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS rules(k TEXT PRIMARY KEY, category_id INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS settings(k TEXT PRIMARY KEY, v TEXT NOT NULL);
    ");
    if (!one('SELECT 1 FROM categories')) {
        foreach ([['Lebensmittel','#e08a1e','🛒'],['Getränke','#0e8f9c','🥤'],['Drogerie','#c4548a','🧴'],['Haushalt','#c2483d','🧽'],
                  ['Kleidung','#7a6ad8','👕'],['Kinder','#b0892a','🧸'],['Auto','#2f6fb0','🚗'],['Wohnen','#0f6b52','🏠'],
                  ['Freizeit','#8a4fa3','🎬'],['Gesundheit','#4f8f3a','💊'],['Sonstiges','#8d968f','📦']] as $c)
            q('INSERT INTO categories(name,color,icon) VALUES(?,?,?)', $c);
    }
}

function norm(string $s): string { return trim(preg_replace('/[^a-zäöüß]+/u', ' ', mb_strtolower($s))); }
function cat_id(string $name): int { return (int)(one('SELECT id FROM categories WHERE name=? AND parent IS NULL', [$name])['id'] ?? one('SELECT id FROM categories ORDER BY id LIMIT 1')['id']); }

/** Kategorie-Vorschlag: zuerst Gelerntes, dann Stichwörter. */
function guess_category(string $name, bool $merchant = false): int {
    $n = norm($name);
    $r = one('SELECT category_id FROM rules WHERE k=?', [($merchant ? 'm:' : 'i:') . $n]);
    if ($r) return (int)$r['category_id'];
    $words = [
        'Getränke' => 'wasser|saft|cola|bier|wein|limo|pfand|kaffee|getränk',
        'Drogerie' => 'dm drogerie|^dm$|rossmann|shampoo|zahn|seife|deo|duschgel|creme',
        'Haushalt' => 'spül|spuel|reiniger|waschmittel|müll|muell|küchenrolle|kuechenrolle|toilettenpapier|schwamm',
        'Kinder' => 'windel|spielzeug|schulheft',
        'Auto' => 'tank|diesel|super e|aral|shell|jet|werkstatt|parken',
        'Kleidung' => 'h m|c a|kik|deichmann|hose|shirt|schuh|socke|jacke',
        'Gesundheit' => 'apotheke|arzt|tablette|pflaster',
        'Freizeit' => 'kino|zoo|restaurant|pizza|eiscafe|schwimmbad',
        'Wohnen' => 'miete|strom|gas|internet|versicherung|rundfunk',
        'Lebensmittel' => 'rewe|edeka|aldi|lidl|kaufland|penny|netto|norma|markt|bäck|fleisch|milch|brot|käse|kaese|gouda|butter|joghurt|banane|apfel|äpfel|tomate|gurke|nudel|reis|wurst|eier|mehl|zucker|obst|gemüse|schoko',
    ];
    foreach ($words as $cat => $re) if (preg_match("/($re)/u", $n)) return cat_id($cat);
    return cat_id('Sonstiges');
}
function learn(string $k, int $cat): void { q('INSERT INTO rules(k,category_id) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET category_id=excluded.category_id', [$k, $cat]); }

/** Fällige wiederkehrende Ausgaben buchen. */
function book_recurring(): int {
    $n = 0; $today = date('Y-m-d');
    db()->exec('BEGIN IMMEDIATE');
    foreach (rows('SELECT * FROM recurring WHERE next<=?', [$today]) as $r) {
        $d = $r['next'];
        while ($d <= $today) {
            q('INSERT INTO expenses(date,merchant,total,paid_by,category_id,recurring_id) VALUES(?,?,?,?,?,?)',
              [$d, $r['merchant'], $r['total'], $r['paid_by'], $r['category_id'], $r['id']]);
            $d = month_day((new DateTime(substr($d, 0, 7) . '-01'))->modify('+1 month')->format('Y-m'), (int)$r['day']); $n++;
        }
        q('UPDATE recurring SET next=? WHERE id=?', [$d, $r['id']]);
    }
    db()->exec('COMMIT');
    return $n;
}
function month_day(string $ym, int $day): string { return $ym . '-' . sprintf('%02d', min($day, (int)date('t', strtotime("$ym-01")))); }
__HB_ENDE__
cat > "$APP/ocr.php" <<'__HB_ENDE__'
<?php
declare(strict_types=1);

function run(array $cmd, int $timeout = 180): string {
    $p = proc_open(array_merge(['timeout', (string)$timeout], $cmd), [1 => ['pipe', 'w'], 2 => ['file', '/dev/null', 'w']], $pipes);
    if (!is_resource($p)) throw new RuntimeException('Programm startet nicht: ' . $cmd[0]);
    $out = stream_get_contents($pipes[1]); fclose($pipes[1]);
    if (proc_close($p) !== 0) throw new RuntimeException('Fehler bei ' . $cmd[0]);
    return (string)$out;
}

/** Bild(er) vorbereiten: PDF wird gerendert, dann drehen, gerade richten, zuschneiden, Kontrast. */
function prepare(string $file, string $mime, string $tmp): array {
    if ($mime === 'application/pdf') {
        run(['pdftoppm', '-r', '200', '-png', '-l', '5', $file, "$tmp/page"]);
        $src = glob("$tmp/page*.png");
    } else $src = [$file];
    $out = [];
    foreach ($src as $i => $s) {
        $o = "$tmp/clean$i.png";
        run(['convert', $s, '-auto-orient', '-colorspace', 'Gray', '-resize', '1600x', '-deskew', '40%',
             '-fuzz', '12%', '-trim', '+repage', '-normalize', '-sharpen', '0x1', '-bordercolor', 'white', '-border', '20', $o]);
        $out[] = $o;
    }
    return $out;
}

/** Liefert Zeilen [Text, Sicherheit 0-100] aus Tesseract. */
function tesseract_lines(array $images): array {
    $lines = [];
    foreach ($images as $img) {
        $tsv = run(['tesseract', $img, 'stdout', '-l', 'deu', '--psm', '4', 'tsv']);
        $g = [];
        foreach (explode("\n", $tsv) as $row) {
            $c = explode("\t", $row);
            if (count($c) < 12 || $c[0] !== '5' || trim($c[11]) === '') continue;
            $k = "$c[1].$c[2].$c[3].$c[4]";
            $g[$k]['w'][] = $c[11]; $g[$k]['c'][] = (float)$c[10];
        }
        foreach ($g as $l) $lines[] = [implode(' ', $l['w']), min($l['c'])];
    }
    return $lines;
}

function cents(string $s): int { return (int)round((float)str_replace(',', '.', str_replace(' ', '', $s)) * 100); }

function parse_receipt(array $lines): array {
    $r = ['merchant' => '', 'date' => '', 'total' => 0, 'items' => []];
    $pending = null; $done = false;
    $shops = 'REWE|EDEKA|ALDI|LIDL|KAUFLAND|PENNY|NETTO|NORMA|ROSSMANN|MÜLLER|ARAL|SHELL|TOOM|OBI|HAGEBAU|BAUHAUS|IKEA|DEICHMANN|KIK|ACTION|TEDI|GLOBUS|KONSUM|DM-DROGERIE|DM';
    foreach ($lines as [$t, $conf]) {
        $t = trim($t);
        if ($r['merchant'] === '' && preg_match("/\\b($shops)\\b/iu", $t, $m)) $r['merchant'] = mb_strtoupper($m[1]) === 'DM-DROGERIE' ? 'dm' : mb_convert_case($m[1], MB_CASE_TITLE);
        if ($r['date'] === '' && preg_match('/\b(\d{2})\.(\d{2})\.(20\d{2}|\d{2})\b/', $t, $m)) {
            $y = strlen($m[3]) === 2 ? "20$m[3]" : $m[3];
            if (checkdate((int)$m[2], (int)$m[1], (int)$y)) $r['date'] = "$y-$m[2]-$m[1]";
        }
        if ($done) continue;
        if (preg_match('/^\W*(summe|gesamt\w*|zu zahlen|total|betrag)\b.*?(\d+\s?[.,]\s?\d{2})/iu', $t, $m)) { $r['total'] = cents($m[2]); $done = true; continue; }
        if (preg_match('/^(\d+)\s*(?:stk\.?\s*)?[x*×]\s*(\d+[.,]\d{2})/iu', $t, $m)) {
            $q = (int)$m[1]; $n = count($r['items']);
            if ($n && $r['items'][$n - 1]['price'] === $q * cents($m[2])) $r['items'][$n - 1]['qty'] = $q;
            else $pending = $q;
            continue;
        }
        if (preg_match('/(zwischensumme|mwst|steuer|rückgeld|gegeben|kartenzahlung|ec-karte|\bkg\s*x|eur\/kg)/iu', $t)) continue;
        if (preg_match('/^(.*\p{L}{2}.*?)\s+(-?\s?\d+\s?[.,]\s?\d{2})\s?(-)?\s?(?:€|EUR)?\s?[AB12]?\s?\*?$/u', $t, $m)) {
            $price = cents($m[2]);
            if (($m[3] ?? '') === '-') $price = -abs($price);
            $name = trim($m[1], " .:*-€");
            if (preg_match('/^(eur|datum|uhrzeit)$/i', $name)) continue;
            $r['items'][] = ['name' => $name, 'qty' => $pending ?? 1, 'price' => $price, 'unsure' => $conf < 65];
            $pending = null;
        }
    }
    if ($r['merchant'] === '') foreach ($lines as [$t]) if (preg_match('/\p{L}{3}/u', $t)) { $r['merchant'] = mb_substr(trim($t), 0, 40); break; }
    return $r;
}

function ollama(array $images): array {
    $schema = ['type' => 'object', 'required' => ['merchant', 'date', 'total', 'items'], 'properties' => [
        'merchant' => ['type' => 'string'], 'date' => ['type' => 'string'], 'total' => ['type' => 'number'],
        'items' => ['type' => 'array', 'items' => ['type' => 'object', 'required' => ['name', 'qty', 'price'],
            'properties' => ['name' => ['type' => 'string'], 'qty' => ['type' => 'number'], 'price' => ['type' => 'number']]]]]];
    $body = json_encode(['model' => setting('model'), 'stream' => false, 'format' => $schema, 'options' => ['temperature' => 0, 'num_ctx' => 8192],
        'messages' => [['role' => 'user', 'images' => array_map(fn($i) => base64_encode(file_get_contents($i)), $images),
        'content' => 'Lies diesen deutschen Kassenzettel. merchant: Laden. date: JJJJ-MM-TT. total: Endsumme in Euro. items: jede Position mit Name, Menge und Zeilenpreis in Euro (Rabatte und Pfandrückgabe negativ). Erfinde nichts.']]]);
    $res = @file_get_contents((cfg('ollama') ?: 'http://127.0.0.1:11434') . '/api/chat', false, stream_context_create(['http' =>
        ['method' => 'POST', 'header' => 'Content-Type: application/json', 'content' => $body, 'timeout' => 1200]]));
    if ($res === false) throw new RuntimeException('Ollama nicht erreichbar');
    $d = json_decode(json_decode($res, true)['message']['content'] ?? '', true);
    if (!is_array($d) || !is_array($d['items'] ?? null)) throw new RuntimeException('Ollama lieferte keine verwertbare Antwort');
    return $d;
}

function process_receipt(array $rec): array {
    $tmp = sys_get_temp_dir() . '/hb' . bin2hex(random_bytes(6));
    mkdir($tmp, 0700);
    try {
        $images = prepare(cfg('data') . '/uploads/' . $rec['file'], $rec['mime'], $tmp);
        $lines = tesseract_lines($images);
        $r = parse_receipt($lines);
        $r['engine'] = 'Tesseract';
        if (setting('engine') === 'ollama' && setting('model') !== '') {
            try {
                $o = ollama($images);
                // Gegenprobe: Preise, die Tesseract nirgends sieht, werden als unsicher markiert.
                $text = str_replace([' ', '.'], ['', ','], implode("\n", array_column($lines, 0)));
                $seen = fn(int $c) => str_contains($text, number_format(abs($c) / 100, 2, ',', ''));
                $items = [];
                foreach ($o['items'] as $i) {
                    $c = (int)round((float)($i['price'] ?? 0) * 100);
                    $items[] = ['name' => (string)($i['name'] ?? ''), 'qty' => (float)($i['qty'] ?? 1) ?: 1, 'price' => $c, 'unsure' => !$seen($c)];
                }
                $date = preg_match('/^\d{4}-\d{2}-\d{2}$/', (string)($o['date'] ?? '')) ? $o['date'] : $r['date'];
                $r = ['merchant' => (string)($o['merchant'] ?? '') ?: $r['merchant'], 'date' => $date,
                      'total' => (int)round((float)($o['total'] ?? 0) * 100) ?: $r['total'], 'items' => $items, 'engine' => 'Ollama'];
            } catch (Throwable $e) { $r['note'] = $e->getMessage() . ' – Tesseract verwendet'; error_log($e->getMessage()); }
        }
        foreach ($r['items'] as &$i) $i['category_id'] = guess_category($i['name']);
        unset($i);
        if (!$r['total']) $r['total'] = array_sum(array_column($r['items'], 'price'));
        $r['category_id'] = guess_category($r['merchant'], true);
        return $r;
    } finally {
        array_map('unlink', glob("$tmp/*"));
        rmdir($tmp);
    }
}
__HB_ENDE__
cat > "$APP/ki.php" <<'__HB_ENDE__'
<?php
declare(strict_types=1);
// Verwaltung der KI-Modelle (Ollama): Liste, Herunterladen, Löschen

const KI_MODELS = [ // Name => [Download in GB, empfohlener RAM in GB]
    'qwen3-vl:2b' => [1.9, 6],
    'qwen3-vl:4b' => [3.3, 8],
    'qwen3-vl:8b' => [6.2, 16],
];

function ki_url(): string { return cfg('ollama') ?: 'http://127.0.0.1:11434'; }

function ki_http(string $method, string $path, ?array $body = null): ?array {
    $res = @file_get_contents(ki_url() . $path, false, stream_context_create(['http' => [
        'method' => $method, 'header' => 'Content-Type: application/json',
        'content' => $body === null ? '' : json_encode($body), 'timeout' => 10]]));
    return $res === false ? null : (json_decode($res, true) ?: []);
}

function ki_valid(string $m): bool {
    return strlen($m) <= 80 && (bool)preg_match('~^[a-zA-Z0-9][a-zA-Z0-9._-]*(/[a-zA-Z0-9][a-zA-Z0-9._-]*)?(:[a-zA-Z0-9._-]+)?$~D', $m);
}

function ki_progress(array $p): void {
    $f = cfg('data') . '/pull.json';
    file_put_contents("$f.tmp", json_encode($p + ['time' => time()]));
    rename("$f.tmp", $f);
}

function ki_pull_state(): ?array {
    $p = json_decode((string)@file_get_contents(cfg('data') . '/pull.json'), true);
    if (!is_array($p)) return null;
    // Seit 15 Minuten keine Meldung mehr: abgebrochen
    if (empty($p['done']) && time() - (int)($p['time'] ?? 0) > 900) return ['model' => $p['model'] ?? '', 'done' => true, 'error' => 'Download abgebrochen, bitte erneut starten'];
    return $p;
}

function ki_status(): array {
    $tags = ki_http('GET', '/api/tags');
    $install = trim((string)@file_get_contents('/run/haushaltsbuch-ki'));
    if (is_file(cfg('data') . '/ki.request')) $install = 'running';
    preg_match('/MemTotal:\s+(\d+)/', (string)@file_get_contents('/proc/meminfo'), $m);
    return [
        'running' => $tags !== null,
        'install' => $install,
        'models' => array_map(fn($x) => ['name' => (string)$x['name'], 'size' => (int)$x['size']], $tags['models'] ?? []),
        'known' => KI_MODELS,
        'engine' => setting('engine', 'tesseract'),
        'model' => setting('model'),
        'pull' => ki_pull_state(),
        'disk' => (float)@disk_free_space(cfg('data')),
        'ram' => (int)round((int)($m[1] ?? 0) / 1048576),
    ];
}

/** Wird als Dienst im Hintergrund ausgeführt (cli.php pull). */
function ki_pull_run(): void {
    $req = cfg('data') . '/pull.request';
    $model = trim((string)@file_get_contents($req));
    @unlink($req);
    if (!ki_valid($model)) return;
    ki_progress(['model' => $model, 'percent' => 0, 'status' => 'Download startet']);
    $h = @fopen(ki_url() . '/api/pull', 'r', false, stream_context_create(['http' => [
        'method' => 'POST', 'header' => 'Content-Type: application/json',
        'content' => json_encode(['model' => $model, 'stream' => true]), 'timeout' => 600]]));
    if (!$h) { ki_progress(['model' => $model, 'done' => true, 'error' => 'Download nicht möglich. Name prüfen.']); return; }
    $ok = false; $error = ''; $last = 0; $percent = 0;
    while (($line = fgets($h)) !== false) {
        $d = json_decode($line, true);
        if (!is_array($d)) continue;
        if (!empty($d['error'])) { $error = (string)$d['error']; break; }
        if (($d['status'] ?? '') === 'success') $ok = true;
        if (!empty($d['total']) && $d['total'] > 100000000) $percent = (int)floor(($d['completed'] ?? 0) / $d['total'] * 100);
        if (time() !== $last) { $last = time(); ki_progress(['model' => $model, 'percent' => $percent, 'status' => (string)($d['status'] ?? '')]); }
    }
    fclose($h);
    if ($ok) { set_setting('model', $model); set_setting('engine', 'ollama'); }
    ki_progress(['model' => $model, 'done' => true, 'percent' => $ok ? 100 : $percent,
        'error' => $ok ? '' : ($error ?: 'Verbindung abgebrochen, bitte erneut starten')]);
}
__HB_ENDE__
cat > "$APP/worker.php" <<'__HB_ENDE__'
<?php
require __DIR__ . '/lib.php';
require __DIR__ . '/ocr.php';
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
            continue;
        }
    } catch (Throwable $e) { error_log($e->getMessage()); }
    if ($once) break;
    sleep(3);
}
__HB_ENDE__
cat > "$APP/cli.php" <<'__HB_ENDE__'
<?php
require __DIR__ . '/lib.php';
require __DIR__ . '/ki.php';
if (PHP_SAPI !== 'cli') exit(1);
[$cmd, $a, $b] = [$argv[1] ?? '', $argv[2] ?? '', getenv('HB_PASS') ?: ''];
migrate();
switch ($cmd) {
    case 'init': break;
    case 'has-admin': exit(one('SELECT 1 FROM users WHERE admin=1') ? 0 : 1);
    case 'admin':
    case 'password':
        if ($a === '' || mb_strlen($b) < 8) { fwrite(STDERR, "Name und Passwort (mind. 8 Zeichen) nötig\n"); exit(1); }
        $h = password_hash($b, PASSWORD_DEFAULT);
        if ($cmd === 'admin') q('INSERT INTO users(name,pass,admin) VALUES(?,?,1) ON CONFLICT(name) DO UPDATE SET pass=excluded.pass, admin=1, active=1', [$a, $h]);
        elseif (!q('UPDATE users SET pass=? WHERE name=?', [$h, $a])->rowCount()) { fwrite(STDERR, "Benutzer nicht gefunden\n"); exit(1); }
        break;
    case 'pull': ki_pull_run(); break;
    case 'set': set_setting($a, $argv[3] ?? ''); break;
    default: fwrite(STDERR, "init | admin NAME | password NAME | set KEY WERT\n"); exit(1);
}
__HB_ENDE__
cat > "$APP/public/index.php" <<'__HB_ENDE__'
<?php
declare(strict_types=1);
require __DIR__ . '/../lib.php';
require __DIR__ . '/../ki.php';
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
         "<meta name=\"csrf\" content=\"{$_SESSION['csrf']}\"><title>Haushaltsbuch</title><link rel=\"stylesheet\" href=\"app.css?v=$v\"></head>",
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
             'users' => rows('SELECT id,name,color,avatar,admin,active FROM users ORDER BY id'),
             'categories' => rows('SELECT * FROM categories ORDER BY COALESCE(parent,id), parent IS NOT NULL, id'),
             'recurring' => rows('SELECT * FROM recurring ORDER BY day'),
             'open' => (int)one("SELECT COUNT(*) n FROM receipts WHERE status<>'saved'")['n'],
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
                exec("timeout 60 convert $p -auto-orient -resize '1600x>' -quality 85 $p 2>/dev/null");
            }
            q('INSERT INTO receipts(file,mime,hash,user_id) VALUES(?,?,?,?)', [$file, $mime, $hash, $me['id']]);
        }
        out(['problems' => $res]);

    case 'receipts':
        $list = rows("SELECT id,mime,status,result,error,user_id,created FROM receipts ORDER BY status='saved', id DESC LIMIT 100");
        foreach ($list as &$r) $r['result'] = $r['result'] ? json_decode($r['result'], true) : null;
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
        if ((!$id || $pass !== '') && mb_strlen($pass) < 8) fail('Passwort: mindestens 8 Zeichen');
        if (one('SELECT 1 FROM users WHERE name=? AND id<>?', [$name, $id])) fail('Name ist schon vergeben');
        $f = [$name, color($in['color'] ?? ''), str($in['avatar'] ?? '🙂', 8), empty($in['active']) && $id && $id !== $me['id'] ? 0 : 1];
        if ($id) { q('UPDATE users SET name=?,color=?,avatar=?,active=? WHERE id=?', [...$f, $id]); if ($pass !== '') q('UPDATE users SET pass=? WHERE id=?', [password_hash($pass, PASSWORD_DEFAULT), $id]); }
        else q('INSERT INTO users(name,color,avatar,active,pass) VALUES(?,?,?,?,?)', [...$f, password_hash($pass, PASSWORD_DEFAULT)]);
        out(['ok' => true]);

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
        $users = array_column(rows('SELECT id,name FROM users'), 'name', 'id');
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
__HB_ENDE__
cat > "$APP/public/app.js" <<'__HB_ENDE__'
'use strict';
const $=s=>document.querySelector(s), csrf=$('meta[name=csrf]').content, dlg=$('#dlg');
const esc=s=>String(s??'').replace(/[&<>"']/g,m=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[m]));
const eur=c=>(c/100).toLocaleString('de-DE',{style:'currency',currency:'EUR'});
const de=d=>d.split('-').reverse().join('.');
const dec=c=>(c/100).toFixed(2).replace('.',',');
const cents=v=>{let s=String(v).replace(/[€\s]/g,'');if(s.includes(','))s=s.replace(/\./g,'').replace(',','.');const n=Number(s);return s!==''&&isFinite(n)?Math.round(n*100):NaN};
const monthName=(m,short)=>new Date(m+'-15').toLocaleDateString('de-DE',short?{month:'short'}:{month:'long',year:'numeric'});
let D=null,view='start',month='',filter={},receipts=[],timer=null;
const DESIGN={'':'Automatisch',light:'Hell',dark:'Dunkel'};
let design='';try{design=localStorage.getItem('design')||'';localStorage.removeItem('theme')}catch{}
if(!DESIGN[design])design='';document.documentElement.className=design;

async function api(a,body,params){
  const url='?'+new URLSearchParams({a,...params});
  const opt=body===undefined?{}:{method:'POST',headers:{'X-CSRF':csrf},body:body instanceof FormData?body:JSON.stringify(body)};
  const r=await fetch(url,opt);let j={};try{j=await r.json()}catch(e){j={error:'Serverfehler ('+r.status+')'}}
  if(r.status===401&&a!=='login'){login();throw new Error(j.error)}
  if(!r.ok)throw new Error(j.error||'Fehler');
  return j;
}
const guard=f=>async(...x)=>{try{await f(...x)}catch(e){alert(e.message)}};
function login(){dlg.close?.();$('#root').innerHTML=`<form class="login card" id="login"><h1>Haushaltsbuch</h1><p class="mut">Bitte anmelden</p><label>Name<input name="name" required autocomplete="username"></label><label>Passwort<input name="pass" type="password" required autocomplete="current-password"></label><p class="err" id="lerr"></p><button class="btn p">Anmelden</button></form>`;
  $('#login').onsubmit=async e=>{e.preventDefault();try{await api('login',Object.fromEntries(new FormData(e.target)));location.reload()}catch(x){$('#lerr').textContent=x.message}}}

async function load(shown){const d=await api('data',undefined,month?{month}:{});const rec=view==='scan'?await api('receipts'):receipts;
  const state=JSON.stringify([d,rec]);D=d;month=D.month;receipts=rec;
  if(shown===undefined||state!==shown)render()}
function show(v){const shown=JSON.stringify([D,receipts]);view=v;if(v!=='list')filter={};render();scrollTo(0,0);return load(shown)}
const cat=id=>D.categories.find(c=>c.id==id)||D.categories[0];
const mainCat=id=>{const c=cat(id);return c.parent?cat(c.parent):c};
const user=id=>D.users.find(u=>u.id==id)||{name:'?',avatar:''};
const sum=a=>a.reduce((s,e)=>s+e.total,0);
/* Betrag je Hauptkategorie: Positionen einzeln, Rest zählt zur Kategorie des Einkaufs */
function cats(){const m=new Map(),add=(id,v)=>{const k=mainCat(id);m.set(k,(m.get(k)||0)+v)};
  for(const e of D.expenses){let rest=e.total;for(const i of e.items){add(i.category_id,i.price);rest-=i.price}if(rest)add(e.category_id,rest)}
  return [...m].filter(x=>x[1]>0).sort((a,b)=>b[1]-a[1])}
function ring(){const c=cats(),t=c.reduce((s,x)=>s+x[1],0);let a=0;if(!t)return 'var(--line)';return 'conic-gradient('+c.map(([k,v])=>{const s=a;a+=v/t*100;return `${k.color} ${s}% ${a}%`}).join(',')+')'}
function legend(){const c=cats(),max=Math.max(1,...c.map(x=>x[1]));return '<div class="legend">'+(c.map(([k,v])=>`<button class="row" data-cat="${k.id}"><span><i class="dot" style="background:${esc(k.color)}"></i>${esc(k.icon)} ${esc(k.name)}</span><b>${eur(v)}</b><i class="mbar" style="width:${v/max*100}%;margin-right:${100-v/max*100}%;background:${esc(k.color)}"></i></button>`).join('')||'<p class="mut">Noch keine Ausgaben in diesem Monat.</p>')+'</div>'}
function bars(n){const a=Object.entries(D.history).slice(-n),max=Math.max(1,...a.map(x=>x[1]));return '<div class="bars">'+a.map(([m,v])=>`<button class="${m===month?'on':''}" data-month="${m}" title="${monthName(m)}: ${eur(v)}"><i style="height:${Math.max(2,v/max*180)}px"></i>${monthName(m,true)}</button>`).join('')+'</div>'}
let curveDays=[];
function curve(){const days=new Date(+month.slice(0,4),+month.slice(5),0).getDate(),last=month===D.today.slice(0,7)?+D.today.slice(8):days,t=sum(D.expenses);
  const mm=month.slice(5),x=d=>(d-1)/(days-1)*580+10;let run=0;curveDays=[];
  for(let d=1;d<=days;d++){const v=sum(D.expenses.filter(e=>+e.date.slice(8)===d));run+=v;curveDays.push({x:x(d),y:165-(t?run/t:0)*145,v,run,label:d+'.'+mm+'.'})}
  const show=curveDays.slice(0,Math.max(last,...D.expenses.map(e=>+e.date.slice(8)))),end=show[show.length-1];
  const l=show.map((p,i)=>(i?'L':'M')+p.x+' '+p.y).join(''),spent=show.filter(p=>p.v),sel=spent[spent.length-1];
  return `<p class="mut">So viel war bis zu welchem Tag ausgegeben. Tippe auf die Linie.</p>
  <svg class="curve" viewBox="0 0 600 175" role="img" aria-label="Verlauf der Ausgaben, Stand ${eur(t)}"><path d="${l}L${end.x} 170L10 170Z" fill="var(--soft)" opacity=".55"/><path d="${l}" fill="none" stroke="var(--acc)" stroke-width="4" stroke-linejoin="round"/>${spent.map(p=>`<circle cx="${p.x}" cy="${p.y}" r="6" fill="var(--acc)"/>`).join('')}<line id="cmark" x1="${sel?sel.x:10}" x2="${sel?sel.x:10}" y1="8" y2="170" stroke="var(--mut)" stroke-dasharray="5 5"/><line x1="0" y1="170" x2="600" y2="170" stroke="var(--line)"/></svg>
  <div class="axis"><span>1.${mm}.</span><span>${Math.ceil(days/2)}.${mm}.</span><span>${days}.${mm}.</span></div>
  <p class="cinfo" id="cinfo">${sel?dayText(sel):''}</p>`}
const dayText=p=>`<b>${p.label}</b> ${p.v?'+ '+eur(p.v):'nichts ausgegeben'} · zusammen <b>${eur(p.run)}</b>`;
function pick(ev){const s=ev.target.closest&&ev.target.closest('svg.curve');if(!s||!curveDays.length)return;const r=s.getBoundingClientRect(),px=(ev.clientX-r.left)/r.width*600;
  const p=curveDays.reduce((a,b)=>Math.abs(b.x-px)<Math.abs(a.x-px)?b:a);$('#cmark').setAttribute('x1',p.x);$('#cmark').setAttribute('x2',p.x);$('#cinfo').innerHTML=dayText(p)}
document.addEventListener('pointerdown',pick);document.addEventListener('pointermove',pick);
const expRows=a=>a.map(e=>`<button class="row" data-exp="${e.id}"><span><i class="dot" style="background:${esc(mainCat(e.category_id).color)}"></i>${esc(e.merchant)}${e.title?' · '+esc(e.title):''}<br><span class="mut">${de(e.date)} · ${esc(cat(e.category_id).name)} · ${esc(user(e.paid_by).avatar)} ${esc(user(e.paid_by).name)}</span></span><b>${eur(e.total)}</b></button>`).join('')||'<p class="mut">Nichts gefunden.</p>';

function start(){const t=sum(D.expenses),h=Object.values(D.history),prev=h[h.length-2],diff=t-prev;
  const who=D.users.map(u=>[u,sum(D.expenses.filter(e=>e.paid_by==u.id))]).filter(([u,v])=>u.active||v);
  return `<div class="hero"><div class="donut" style="background:${ring()}"><div class="hole"><span>Alle zusammen</span><b>${eur(t)}</b><span>bezahlt</span></div></div><div style="font-size:14px;text-align:center">${who.map(([u,v])=>`${esc(u.avatar)} ${esc(u.name)} ${eur(v)}`).join(' · ')}</div></div>
  <div class="tiles desk"><div class="card"><div class="mut">Im Monat bezahlt, alle zusammen</div><div class="big">${eur(t)}</div><div class="mut">${prev?eur(Math.abs(diff))+(diff<0?' weniger':' mehr')+' als im Vormonat':'Kein Vormonat zum Vergleich'}</div></div>${who.map(([u,v])=>`<div class="card"><div class="mut"><i class="dot" style="background:${esc(u.color)}"></i>${esc(u.avatar)} ${esc(u.name)} bezahlt</div><div class="big">${eur(v)}</div><div class="mut">${t?Math.round(v/t*100):0} % aller Ausgaben</div></div>`).join('')}</div>
  <div class="two"><section class="card"><h2 class="desk">Wofür</h2><div class="donutwrap"><div class="donut desk" style="background:${ring()}"><div class="hole"></div></div>${legend()}</div></section><section class="card"><h2>Letzte 6 Monate</h2>${bars(6)}</section></div>
  <div class="two">${t?`<section class="card"><h2>Schon bezahlt: ${eur(t)}</h2>${curve()}</section>`:''}<section class="card"><h2>Zuletzt erfasst</h2>${expRows(D.expenses.slice(0,5))}</section></div>`}
function list(){const opt=(v,t,s)=>`<option value="${v}" ${v==s?'selected':''}>${esc(t)}</option>`;
  return `<form class="card" id="search"><label>Suche (Laden, Artikel, Notiz)<input name="q" value="${esc(filter.q)}"></label><details class="filter" ${innerWidth>760||filter.cat||filter.user||filter.from||filter.to?'open':''}><summary>Filter</summary><div class="two"><label>Kategorie<select name="cat">${opt('','Alle',filter.cat)}${D.categories.map(c=>opt(c.id,(c.parent?'– ':'')+c.name,filter.cat)).join('')}</select></label><label>Bezahlt von<select name="user">${opt('','Alle',filter.user)}${D.users.map(u=>opt(u.id,u.name,filter.user)).join('')}</select></label><label>Von<input type="date" name="from" value="${esc(filter.from)}"></label><label>Bis<input type="date" name="to" value="${esc(filter.to)}"></label></div></details></form><div class="card" id="hits"></div>`}
let found=[],seq=0;
async function search(){const n=++seq,p=Object.fromEntries(Object.entries(filter).filter(x=>x[1]));const r=await api('search',undefined,p);if(n!==seq||!$('#hits'))return;found=r;$('#hits').innerHTML=`<h2>${r.length} Einträge · ${eur(sum(r))}</h2>`+expRows(r)}
const STATUS={queued:'wartet',processing:'wird gelesen …',ready:'bitte prüfen',error:'Fehler',saved:'gespeichert'};
function scans(){return `<div class="card drop" id="drop"><h2>Kassenzettel erkennen lassen</h2><p class="mut">Foto oder PDF hierher ziehen oder auswählen. Erkennung: ${D.settings.engine==='ollama'?'Vision-Modell (Ollama)':'Tesseract'}</p><div class="bar" style="justify-content:center"><label class="btn p" style="margin:0">Foto aufnehmen<input type="file" accept="image/*" capture="environment" hidden data-up></label><label class="btn" style="margin:0">Dateien wählen<input type="file" accept="image/jpeg,image/png,image/webp,application/pdf" multiple hidden data-up></label></div></div>
  <div class="card"><h2>Bons</h2>${receipts.map(r=>`<div class="row bon"><span><b>${esc(r.result?.merchant||'Bon '+r.id)}</b><br><span class="mut">${de(r.created.slice(0,10))} · ${STATUS[r.status]}${r.error?' · '+esc(r.error):''}</span></span><span class="bar">${r.status==='ready'?`<button class="btn p" data-review="${r.id}">Prüfen</button>`:''}${r.status==='error'?`<button class="btn" data-retry="${r.id}">Nochmal</button><button class="btn" data-manual="${r.id}">Von Hand</button>`:''}<a class="btn" href="?a=receipt_file&id=${r.id}" target="_blank">Bild</a>${r.status!=='saved'?`<button class="btn d" data-rdel="${r.id}">Löschen</button>`:''}</span></div>`).join('')||'<p class="mut">Noch kein Bon hochgeladen.</p>'}</div>`}
function year(){return `<div class="tiles"><div class="card"><div class="mut">${month.slice(0,4)} bezahlt, alle zusammen</div><div class="big">${eur(D.year)}</div></div><div class="card"><div class="mut">Schnitt der letzten Monate mit Ausgaben</div><div class="big">${eur((a=>a.length?sum(a.map(v=>({total:v})))/a.length:0)(Object.values(D.history).filter(v=>v)))}</div></div></div>
  <div class="card"><h2>12 Monate</h2>${bars(12)}</div><div class="card"><h2>Top-Läden ${month.slice(0,4)}</h2>${D.merchants.map(m=>`<button class="row" data-shop="${esc(m.name)}"><span>${esc(m.name)} <span class="mut">${m.n}×</span></span><b>${eur(m.total)}</b></button>`).join('')||'<p class="mut">Noch nichts.</p>'}</div>
  <div class="bar"><a class="btn" href="?a=csv&period=${month}">CSV Monat</a><a class="btn" href="?a=csv&period=${month.slice(0,4)}">CSV Jahr</a><button class="btn" data-print>Drucken / PDF</button></div>`}
function more(){const catOpts=D.categories.map(c=>`<option value="${c.id}">${esc((c.parent?'– ':'')+c.name)}</option>`).join('');
  return `<div class="two"><section class="card"><h2>Wiederkehrende Ausgaben</h2>${D.recurring.map(r=>`<div class="row"><span>${esc(r.merchant)}<br><span class="mut">am ${r.day}. · ${esc(user(r.paid_by).name)}</span></span><span class="bar"><b>${eur(r.total)}</b><button class="btn d" data-recdel="${r.id}">Beenden</button></span></div>`).join('')}
  <form data-form="recurring_save"><label>Empfänger<input name="merchant" required placeholder="Miete"></label><label>Betrag in €<input name="total" required inputmode="decimal"></label><label>Tag im Monat<input name="day" type="number" min="1" max="31" value="1"></label><label>Kategorie<select name="category_id">${catOpts}</select></label><label>Bezahlt von<select name="paid_by">${D.users.filter(u=>u.active).map(u=>`<option value="${u.id}">${esc(u.name)}</option>`).join('')}</select></label><button class="btn p">Anlegen</button></form></section>
  ${D.me.admin?`<section class="card"><h2>Kategorie anlegen</h2><form data-form="category_save"><label>Name<input name="name" required></label><label>Unterkategorie von<select name="parent"><option value="">– eigene Hauptkategorie –</option>${D.categories.filter(c=>!c.parent).map(c=>`<option value="${c.id}">${esc(c.name)}</option>`).join('')}</select></label><label>Symbol (Emoji)<input name="icon"></label><label>Farbe<input type="color" name="color" value="#0f6b52"></label><button class="btn p">Anlegen</button></form></section>`:''}
  ${D.me.admin?`<section class="card"><h2>Personen</h2>${D.users.map(u=>`<button class="row" data-user="${u.id}"><span>${esc(u.avatar)} ${esc(u.name)}${u.active?'':' (deaktiviert)'}</span><b class="mut">ändern</b></button>`).join('')}<div class="actions"><button class="btn p" data-user="0">Person hinzufügen</button></div></section>
  <section class="card" id="ki"><h2>Bon-Erkennung</h2><p class="mut">Lädt …</p></section>`:''}
  <section class="card"><h2>Mein Konto</h2><form data-form="password"><label>Neues Passwort<input type="password" name="pass" minlength="8" required autocomplete="new-password"></label><button class="btn">Ändern</button></form><div class="actions"><button class="btn" data-theme>Design: ${DESIGN[design]}</button><button class="btn d" data-logout>Abmelden</button></div></section></div>`}

const gb=b=>(b/1e9).toLocaleString('de-DE',{maximumFractionDigits:1})+' GB';
let kiTimer=null;
async function ki(){clearTimeout(kiTimer);const box=$('#ki');if(!box)return;
  const k=await api('ki');if(!box.isConnected)return;
  const loading=k.pull&&!k.pull.done, installing=k.install==='running';
  const active=k.engine==='ollama'?k.model:'';
  const use=(m,label)=>active===m?'<b>aktiv</b>':`<button class="btn" data-kiuse="${esc(m)}">${label}</button>`;
  let h=`<h2>Bon-Erkennung</h2><p class="mut">Arbeitsspeicher ${k.ram} GB · frei auf der Platte ${gb(k.disk)}</p>
    <div class="row"><span>Tesseract<br><span class="mut">schnell, immer dabei</span></span>${use('','Verwenden')}</div>`;
  if(!k.running){
    h+=installing?'<p>KI wird installiert, das dauert ein paar Minuten …</p>'
      :`${k.install==='error'?'<p class="err">Installation fehlgeschlagen. Protokoll: /var/log/haushaltsbuch/ki.log</p>':''}<div class="actions"><button class="btn p" data-kiinstall>KI installieren</button></div><p class="mut">Lädt Ollama herunter (rund 1,5 GB Download).</p>`;
  }else{
    const have=k.models.map(m=>m.name), names=[...new Set([...Object.keys(k.known),...have])];
    for(const n of names){
      const m=k.models.find(x=>x.name===n), info=k.known[n];
      const sub=m?`geladen · ${gb(m.size)}`:`${info[0].toLocaleString('de-DE')} GB Download`;
      const warn=info&&k.ram<info[1]?` · braucht ${info[1]} GB RAM`:'';
      h+=`<div class="row"><span>${esc(n)}<br><span class="mut">${sub}${warn}</span></span><span class="bar">${m
        ?`${use(n,'Verwenden')}<button class="btn d" data-kidel="${esc(n)}">Löschen</button>`
        :`<button class="btn" data-kipull="${esc(n)}" ${loading?'disabled':''}>Laden</button>`}</span></div>`;
    }
    if(loading)h+=`<p>${esc(k.pull.model)}: ${k.pull.percent||0} % <span class="mut">${esc(k.pull.status||'')}</span></p><progress max="100" value="${k.pull.percent||0}" style="width:100%"></progress>`;
    else if(k.pull&&k.pull.error)h+=`<p class="err">${esc(k.pull.model)}: ${esc(k.pull.error)}</p>`;
    h+=`<form id="kiform" class="actions"><input name="model" placeholder="anderes Bild-Modell" aria-label="Modellname"><button class="btn" ${loading?'disabled':''}>Laden</button></form>`;
  }
  const typing=box.querySelector('#kiform input')?.value||'';
  box.innerHTML=h;const inp=box.querySelector('#kiform input');if(inp)inp.value=typing;
  if(loading||installing)kiTimer=setTimeout(()=>ki().catch(()=>{}),2000);
}
document.addEventListener('submit',guard(async ev=>{if(ev.target.id!=='kiform')return;ev.preventDefault();
  const model=ev.target.model.value.trim();if(!model)return;await api('ki_pull',{model});ev.target.reset();await ki()}));

const ICON={start:'M3 11l9-8 9 8M5 10v10h5v-6h4v6h5V10',list:'M8 6h12M8 12h12M8 18h12M3.5 6h.01M3.5 12h.01M3.5 18h.01',scan:'M6 3h12v18l-3-2-3 2-3-2-3 2zM9 8h6M9 12h6',year:'M5 20v-8M12 20V4M19 20v-11'};
const svg=d=>`<svg viewBox="0 0 24 24" aria-hidden="true"><path d="${d}"/></svg>`;
const V={start:['Übersicht','Start',start],list:['Ausgaben','Ausgaben',list],scan:['Kassenzettel','Bons',scans],year:['Jahr','Jahr',year],more:['Einstellungen','Mehr',more]};
function render(){const m=innerWidth<=760;
  $('#root').innerHTML=`<div class="app"><nav><b>Haushaltsbuch</b>${Object.keys(V).map((k,i)=>(i===2?'<button class="plus" data-add aria-label="Neue Ausgabe"><i>'+svg('M12 5v14M5 12h14')+'</i></button>':'')+`<button data-v="${k}" class="${k===view?'on':''} ${k==='more'&&m?'deskonly':''}">${ICON[k]?svg(ICON[k]):''}<span>${V[k][m?1:0]}${k==='scan'&&D.open?' ('+D.open+')':''}</span></button>`).join('')}</nav>
  <main><header><div class="bar"><button class="btn" data-step="-1" aria-label="Vormonat">‹</button><h1>${view==='start'?monthName(month):view==='year'?'Jahr '+month.slice(0,4):view==='list'?'Ausgaben':V[view][0]}</h1><button class="btn" data-step="1" aria-label="Folgemonat">›</button></div>
  <div class="bar">${m?'<button class="btn" data-v="more">⚙ Mehr</button>':''}<button class="btn desk" data-v="scan">Bon hochladen</button><button class="btn p desk" data-add>+ Ausgabe</button></div></header><div class="stack">${V[view][2]()}</div></main></div>`;
  if(view==='list')guard(search)();if(view==='more'&&D.me.admin)ki().catch(e=>alert(e.message));poll()}
function poll(){clearTimeout(timer);if(view!=='scan'||!receipts.some(r=>r.status==='queued'||r.status==='processing'))return;
  timer=setTimeout(guard(async()=>{const r=await api('receipts');if(JSON.stringify(r)!==JSON.stringify(receipts)){receipts=r;if(!dlg.open)render();else poll()}else poll()}),2500)}

/* Erfassen und Prüfen: ein Formular für Handeingabe, Bearbeiten und Bon */
function editor(e,receipt){
  const isNew=!e.id,defDate=month===D.today.slice(0,7)?D.today:month+'-01';
  e={date:defDate,merchant:'',title:'',total:0,paid_by:D.me.id,category_id:D.categories.find(c=>c.name==='Sonstiges')?.id,payment:'',note:'',items:[],...e};
  const catSel=(name,v)=>`<select name="${name}">${D.categories.map(c=>`<option value="${c.id}" ${c.id==v?'selected':''}>${esc((c.parent?'– ':'')+c.name)}</option>`).join('')}</select>`;
  const item=i=>`<div class="item ${i.unsure?'unsure':''}"><input class="in" aria-label="Artikel" value="${esc(i.name)}" placeholder="Artikel"><input class="iq" aria-label="Menge" inputmode="decimal" value="${String(i.qty??1).replace('.',',')}"><input class="ip" aria-label="Preis" inputmode="decimal" value="${i.price!=null?dec(i.price):''}" placeholder="0,00"><button type="button" class="btn" data-idel aria-label="Position entfernen">×</button>${catSel('ic',i.category_id??e.category_id)}${i.unsure?'<small>bitte prüfen</small>':''}</div>`;
  const form=`<form id="ed" novalidate><h2>${receipt?'Bon prüfen':isNew?'Neue Ausgabe':'Ausgabe'}</h2>${e.note_ocr?`<p class="mut">${esc(e.note_ocr)}</p>`:''}
   <label>Wo gekauft? *<input name="merchant" value="${esc(e.merchant)}" autocomplete="off"></label>
   <label>Gesamtbetrag in € *<input name="total" inputmode="decimal" value="${e.total?dec(e.total):''}" placeholder="23,45"></label>
   <label>Datum<input type="date" name="date" value="${esc(e.date)}"></label>
   <label>Bezahlt von<select name="paid_by">${D.users.filter(u=>u.active||u.id==e.paid_by).map(u=>`<option value="${u.id}" ${u.id==e.paid_by?'selected':''}>${esc(u.name)}</option>`).join('')}</select></label>
   <label>Kategorie${catSel('category_id',e.category_id)}</label>
   <details ${e.items.length?'open':''}><summary>Einzelne Artikel (freiwillig)</summary><div id="items">${e.items.map(item).join('')}</div><button type="button" class="btn" id="iadd">+ Artikel</button></details>
   <p id="sum" class="mut"></p>
   <details ${e.title||e.note||e.payment?'open':''}><summary>Weitere Angaben</summary><label>Titel<input name="title" value="${esc(e.title)}"></label><label>Zahlungsart<select name="payment">${['','Bar','Karte','Überweisung','Lastschrift','PayPal'].map(p=>`<option ${p===e.payment?'selected':''}>${p}</option>`).join('')}</select></label><label>Notiz<textarea name="note">${esc(e.note)}</textarea></label></details>
   ${isNew&&!receipt?'<label><input type="checkbox" name="monthly">Jeden Monat wiederholen</label>':''}
   ${e.receipt_id&&!receipt?`<p><a class="btn" target="_blank" href="?a=receipt_file&id=${e.receipt_id}">Bon ansehen</a></p>`:''}
   <p class="err" id="ferr" role="alert"></p><div class="actions">${isNew?'':'<button type="button" class="btn d" id="del">Löschen</button><button type="button" class="btn" id="prices">Preisverlauf</button>'}<button type="button" class="btn" data-close>Abbrechen</button><button class="btn p">Speichern</button></div></form>`;
  dlg.className=receipt?'wide':'';
  dlg.innerHTML=receipt?`<div class="review"><div>${receipt.mime==='application/pdf'?`<a class="btn" target="_blank" href="?a=receipt_file&id=${receipt.id}">PDF öffnen</a>`:`<a target="_blank" href="?a=receipt_file&id=${receipt.id}"><img alt="Kassenzettel" src="?a=receipt_file&id=${receipt.id}"></a>`}</div>${form}</div>`:form;
  dlg.showModal();
  const f=$('#ed'),collect=()=>[...f.querySelectorAll('.item')].map(r=>({name:r.querySelector('.in').value.trim(),qty:Number(r.querySelector('.iq').value.replace(',','.'))||1,price:cents(r.querySelector('.ip').value),category_id:+r.querySelector('select').value})).filter(i=>i.name);
  const check=()=>{const it=collect(),t=cents(f.total.value),s=it.reduce((a,i)=>a+(i.price||0),0);const el=$('#sum');el.className=it.length&&s!==t?'err':'mut';el.textContent=!it.length?'':s===t?`Artikel = Summe ${eur(t)}`:`Artikel ${eur(s)}, Summe ${eur(t||0)}: Abweichung ${eur((t||0)-s)}`};
  check();f.oninput=check;
  $('#iadd').onclick=()=>{$('#items').insertAdjacentHTML('beforeend',item({name:'',category_id:+f.category_id.value}));check()};
  $('#items').onclick=ev=>{if(ev.target.closest('[data-idel]')){ev.target.closest('.item').remove();check()}};
  f.merchant.onchange=guard(async()=>{if(isNew&&!receipt&&f.merchant.value)f.category_id.value=(await api('guess',undefined,{name:f.merchant.value})).category_id});
  if(!isNew){$('#del').onclick=guard(async()=>{if(confirm('Diese Ausgabe löschen?')){await api('delete',{id:e.id});dlg.close();await load()}});
    $('#prices').onclick=guard(async()=>{const names=collect().map(i=>i.name);if(!names.length)return alert('Keine Artikel erfasst.');let h='<h2>Preisverlauf</h2>';for(const n of [...new Set(names)].slice(0,30)){const r=await api('prices',undefined,{name:n});h+=`<h2>${esc(n)}</h2>`+r.map(x=>`<div class="row"><span>${de(x.date)} · ${esc(x.merchant)}</span><b>${eur(Math.round(x.price/(x.qty||1)))}</b></div>`).join('')}dlg.innerHTML=h+'<div class="actions"><button class="btn p" data-close>Schließen</button></div>'})}
  let busy=false;
  f.onsubmit=async ev=>{ev.preventDefault();if(busy)return;const err=m=>$('#ferr').textContent=m;
    const items=collect(),total=cents(f.total.value);
    if(!f.merchant.value.trim())return err('Bitte angeben, wo gekauft wurde');
    if(!total)return err('Bitte den Gesamtbetrag eingeben');
    if(items.some(i=>!isFinite(i.price)))return err('Bei einem Artikel fehlt der Preis');
    if(items.length&&items.reduce((a,i)=>a+i.price,0)!==total&&!confirm('Die Artikel ergeben nicht die Gesamtsumme. Trotzdem speichern?'))return;
    const body={id:e.id,receipt_id:e.receipt_id,date:f.date.value,merchant:f.merchant.value,total,paid_by:+f.paid_by.value,category_id:+f.category_id.value,title:f.title.value,payment:f.payment.value,note:f.note.value,monthly:f.monthly?.checked,items};
    busy=true;
    try{let r=await api('save',body);if(r.duplicate){if(!confirm('Gleicher Laden, Betrag und Datum gibt es schon. Trotzdem speichern?'))return;await api('save',{...body,force:true})}
      dlg.close();month=body.date.slice(0,7);await load()}catch(x){err(x.message)}finally{busy=false}};
}
function userForm(id){const u=D.users.find(x=>x.id==id)||{id:0,name:'',color:'#2f6fb0',avatar:'🙂',active:1};
  dlg.className='';dlg.innerHTML=`<form data-form="user_save"><h2>${u.id?'Person ändern':'Neue Person'}</h2><input type="hidden" name="id" value="${u.id}"><label>Name<input name="name" value="${esc(u.name)}" required></label><label>Passwort ${u.id?'(leer = unverändert)':''}<input type="password" name="pass" autocomplete="new-password"></label><label>Avatar (Emoji)<input name="avatar" value="${esc(u.avatar)}"></label><label>Farbe<input type="color" name="color" value="${esc(u.color)}"></label><label><input type="checkbox" name="active" ${u.active?'checked':''}>Aktiv</label><div class="actions"><button type="button" class="btn" data-close>Abbrechen</button><button class="btn p">Speichern</button></div></form>`;dlg.showModal()}
const upload=guard(async files=>{if(!files.length)return;const fd=new FormData();for(const f of files)fd.append('files[]',f);const r=await api('upload',fd);if(r.problems.length)alert(r.problems.join('\n'));view='scan';await load()});

document.addEventListener('click',guard(async ev=>{const b=ev.target.closest('button');if(!b)return;const d=b.dataset;
  if('close' in d)dlg.close();
  else if(d.v)await show(d.v);
  else if('add' in d)editor({});
  else if(d.step){const x=new Date(month+'-15');x.setMonth(x.getMonth()+ +d.step);month=x.toISOString().slice(0,7);if(view==='list'){filter.from=month+'-01';filter.to=month+'-'+new Date(+month.slice(0,4),+month.slice(5),0).getDate()}await load()}
  else if(d.month){month=d.month;view='start';await load()}
  else if(d.cat){view='list';filter={cat:d.cat,from:month+'-01',to:month+'-31'.replace('31',String(new Date(+month.slice(0,4),+month.slice(5),0).getDate()))};render()}
  else if(d.shop){view='list';filter={q:d.shop};render()}
  else if(d.exp){const e=[...found,...D.expenses].find(x=>x.id==d.exp);editor(structuredClone(e))}
  else if(d.review){const r=receipts.find(x=>x.id==d.review),x=r.result;editor({merchant:x.merchant,date:x.date||D.today,total:x.total,category_id:x.category_id,items:x.items,receipt_id:r.id,paid_by:r.user_id,note_ocr:`Erkannt mit ${x.engine}. ${x.note||''} Bitte alles prüfen.`},r)}
  else if(d.manual){const r=receipts.find(x=>x.id==d.manual);editor({receipt_id:r.id},r)}
  else if(d.retry){await api('receipt_retry',{id:+d.retry});await load()}
  else if(d.rdel){if(confirm('Bon löschen?')){await api('receipt_delete',{id:+d.rdel});await load()}}
  else if(d.recdel){if(confirm('Diese wiederkehrende Ausgabe beenden?')){await api('recurring_delete',{id:+d.recdel});await load()}}
  else if(d.user!==undefined)userForm(d.user);
  else if('kiinstall' in d){await api('ki_install',{});await ki()}
  else if(d.kipull){await api('ki_pull',{model:d.kipull});await ki()}
  else if(d.kiuse!==undefined){await api('ki_use',{model:d.kiuse});await load()}
  else if(d.kidel){if(confirm('Modell '+d.kidel+' löschen?')){await api('ki_delete',{model:d.kidel});await load()}}
  else if('print' in d)print();
  else if('theme' in d){design={'':'light',light:'dark',dark:''}[design];document.documentElement.className=design;try{localStorage.setItem('design',design)}catch{}render()}
  else if('logout' in d){await api('logout',{});location.reload()}
}));
let wait;
document.addEventListener('input',ev=>{const f=ev.target.closest('#search');if(!f)return;filter=Object.fromEntries(new FormData(f));clearTimeout(wait);wait=setTimeout(guard(search),250)});
document.addEventListener('change',ev=>{if('up' in ev.target.dataset)upload(ev.target.files)});
for(const t of ['dragover','dragleave','drop'])document.addEventListener(t,ev=>{const z=ev.target.closest?.('#drop');ev.preventDefault();if(!z)return;z.classList.toggle('over',t==='dragover');if(t==='drop')upload(ev.dataTransfer.files)});
document.addEventListener('submit',guard(async ev=>{const f=ev.target,a=f.dataset.form;if(f.id==='search'){ev.preventDefault();return}if(!a)return;ev.preventDefault();
  const b=Object.fromEntries(new FormData(f));if('total' in b){b.total=cents(b.total);if(!b.total)throw new Error('Bitte einen Betrag eingeben')}
  await api(a,b);dlg.close();await load();if(a==='password')alert('Passwort geändert')}));
matchMedia('(max-width:760px)').addEventListener('change',()=>D&&render());
load().catch(e=>{if(!$('#login'))$('#root').innerHTML=`<p class="login err">${esc(e.message)}</p>`});
// iOS ignoriert user-scalable=no, deshalb Zweifinger-Zoom hier abfangen
document.addEventListener('gesturestart',e=>e.preventDefault(),{passive:false});
__HB_ENDE__
cat > "$APP/public/app.css" <<'__HB_ENDE__'
:root{--bg:#f4f5f2;--card:#fff;--ink:#16201c;--mut:#56635d;--acc:#0f6b52;--on:#fff;--soft:#b8d4ca;--line:#dde2df;--hero:#10261f;--warn:#fff1d6;--bad:#b3362c}
@media(prefers-color-scheme:dark){:root:not(.light){--bg:#0d1412;--card:#17231f;--ink:#eaf2ee;--mut:#a9bdb5;--acc:#7fe0bb;--on:#08120f;--soft:#2c5245;--line:#2a3833;--hero:#17231f;--warn:#4a3a14;--bad:#ff9b8f;color-scheme:dark}}
:root.dark{--bg:#0d1412;--card:#17231f;--ink:#eaf2ee;--mut:#a9bdb5;--acc:#7fe0bb;--on:#08120f;--soft:#2c5245;--line:#2a3833;--hero:#17231f;--warn:#4a3a14;--bad:#ff9b8f;color-scheme:dark}
*{box-sizing:border-box}
body{margin:0;font-family:system-ui,sans-serif;background:var(--bg);color:var(--ink)}
.app{display:flex;min-height:100vh}
nav{width:208px;flex:none;background:#10261f;color:#e8f1ed;padding:28px 16px;display:flex;flex-direction:column;gap:6px}
nav b{font-size:20px;margin:0 0 20px 6px}
nav button{background:none;border:0;color:inherit;font:inherit;text-align:left;padding:12px 14px;border-radius:10px;cursor:pointer}
nav button.on{background:#1f4438;font-weight:600}
nav .plus{display:none}
main{flex:1;min-width:0;padding:28px 32px;display:flex;flex-direction:column;gap:16px}
header,.bar{display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap}
.bar{justify-content:flex-start}
h1{margin:0;font-size:28px}h2{margin:0 0 14px;font-size:17px}
.btn{min-height:44px;padding:8px 16px;border-radius:12px;border:1px solid var(--line);background:var(--card);color:var(--ink);font:inherit;cursor:pointer;text-decoration:none;display:inline-flex;align-items:center;white-space:nowrap}
.btn.p{background:var(--acc);border-color:var(--acc);color:var(--on);font-weight:600}
.btn.d{color:var(--bad)}
.card{background:var(--card);border-radius:18px;padding:20px;min-width:0}
.stack{display:grid;grid-template-columns:minmax(0,1fr);gap:16px}
.tiles{display:grid;gap:16px;grid-template-columns:repeat(auto-fit,minmax(200px,1fr))}
.two{display:grid;gap:16px;grid-template-columns:repeat(auto-fit,minmax(min(360px,100%),1fr))}
.big{font-size:32px;font-weight:700}.mut{color:var(--mut);font-size:14px}
.row{display:flex;justify-content:space-between;align-items:center;gap:12px;width:100%;background:none;border:0;border-bottom:1px solid var(--line);color:inherit;font:inherit;text-align:left;padding:11px 0;cursor:pointer}
.row>b{white-space:nowrap}.row>span{min-width:0;overflow-wrap:anywhere}
.dot{display:inline-block;width:12px;height:12px;border-radius:4px;margin-right:8px}
.donutwrap{display:flex;gap:24px;align-items:center;flex-wrap:wrap}
.legend{flex:1;min-width:200px}.mbar{display:none}
.donut{width:180px;height:180px;border-radius:50%;flex:none;display:grid;place-items:center;animation:spin .7s ease-out}
.hole{width:112px;height:112px;border-radius:50%;background:var(--card)}
.bars{display:flex;gap:8px;align-items:flex-end;height:215px;font-size:12px;color:var(--mut);text-align:center}
.bars button{flex:1;min-width:0;background:none;border:0;padding:0;color:inherit;font:inherit;cursor:pointer}
.bars i{display:block;background:var(--soft);border-radius:8px;transform-origin:bottom;animation:grow .6s ease-out}
.bars button.on i{background:var(--acc)}
@keyframes grow{from{transform:scaleY(0)}}@keyframes spin{from{transform:rotate(-90deg);opacity:0}}
@media(prefers-reduced-motion:reduce){*{animation:none!important}}
.hero{display:none}
dialog{border:0;border-radius:20px;padding:22px;width:min(460px,96vw);max-height:94vh;background:var(--card);color:var(--ink)}
dialog.wide{width:min(1000px,96vw)}
dialog::backdrop{background:#0008}
label{display:block;font-size:14px;color:var(--mut);margin-bottom:12px}
input,select,textarea{width:100%;min-height:44px;margin-top:4px;border-radius:10px;border:1px solid var(--line);background:var(--bg);color:var(--ink);font:inherit;padding:6px 10px}
input[type=checkbox]{width:auto;min-height:0;margin-right:8px}
input[type=color]{padding:2px}
.actions{display:flex;gap:8px;justify-content:flex-end;flex-wrap:wrap;margin-top:14px}
.review{display:grid;grid-template-columns:minmax(0,2fr) minmax(0,3fr);gap:20px}
.review img,.review iframe{width:100%;border-radius:12px;border:1px solid var(--line)}.review iframe{height:60vh}
.item{display:grid;grid-template-columns:minmax(0,1fr) 62px 90px 44px;gap:6px;padding:6px;border-radius:12px}
.item select{grid-column:1/4}.item.unsure{background:var(--warn)}
.item .btn{justify-content:center;padding:0;margin-top:4px}
.drop{border:2px dashed var(--soft);text-align:center}.drop.over{border-color:var(--acc)}
.err{color:var(--bad)}
.login{max-width:360px;margin:12vh auto;padding:0 16px}
@media(max-width:760px){
 nav{position:fixed;left:0;right:0;bottom:0;width:auto;height:calc(72px + env(safe-area-inset-bottom));flex-direction:row;justify-content:space-around;align-items:center;padding:0 4px env(safe-area-inset-bottom);background:var(--card);color:var(--ink);border-top:1px solid var(--line);z-index:2}
 nav{gap:0;align-items:stretch;justify-content:stretch}
 nav b,nav .deskonly{display:none}
 nav button{flex:1 1 0;min-width:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:3px;padding:0;font-size:12px;text-align:center;border-radius:0;color:var(--mut)}
 nav button svg{width:24px;height:24px}
 nav button.on{background:none;color:var(--acc)}
 nav button:active{opacity:.5}
 nav .plus{display:flex}
 nav .plus i{display:flex;align-items:center;justify-content:center;width:52px;height:52px;border-radius:18px;background:var(--acc);color:var(--on)}
 nav .plus svg{width:28px;height:28px;stroke-width:2.6}
 main{padding:20px 14px 110px}h1{font-size:20px}
 .desk{display:none!important}
 .hero{display:flex;flex-direction:column;align-items:center;gap:12px;background:var(--hero);color:#fff;border-radius:22px;padding:20px}
 .hero .donut{width:220px;height:220px}
 .hero .hole{width:176px;height:176px;background:var(--hero);display:flex;flex-direction:column;align-items:center;justify-content:center;font-size:13px}
 .hero .hole b{font-size:28px}
 .review{grid-template-columns:minmax(0,1fr)}.review img{max-height:34vh;object-fit:contain}
}
@media(max-width:760px){
 :root.dark .hero .donut{background:none!important;width:auto;height:auto}
 :root.dark .hero .hole{width:auto;height:auto;background:none;padding:8px}
 :root.dark .hero .hole b{font-size:44px;color:var(--acc)}
 :root.dark .legend .row{flex-wrap:wrap;border:0;row-gap:6px}
 :root.dark .mbar{display:block;height:8px;border-radius:8px;flex-basis:100%;max-width:100%}
 :root.dark .legend .row .mbar{flex:none}
}
@media(max-width:760px) and (prefers-color-scheme:dark){
 :root:not(.light) .hero .donut{background:none!important;width:auto;height:auto}
 :root:not(.light) .hero .hole{width:auto;height:auto;background:none;padding:8px}
 :root:not(.light) .hero .hole b{font-size:44px;color:var(--acc)}
 :root:not(.light) .legend .row{flex-wrap:wrap;border:0;row-gap:6px}
 :root:not(.light) .mbar{display:block;height:8px;border-radius:8px;flex-basis:100%;max-width:100%}
 :root:not(.light) .legend .row .mbar{flex:none}
}
.filter summary{cursor:pointer;min-height:44px;display:flex;align-items:center;font-weight:600}
.filter summary::after{content:"▾";margin-left:8px}.filter[open] summary::after{content:"▴"}
@media(min-width:761px){.filter summary{display:none}}
@media(max-width:760px){
 .row.bon{flex-direction:column;align-items:stretch;gap:8px}
}
button,.btn,label,summary{touch-action:manipulation;-webkit-tap-highlight-color:transparent}
nav svg{fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
@media(min-width:761px){nav svg{display:none}}
html{touch-action:pan-x pan-y;-webkit-text-size-adjust:100%;text-size-adjust:100%}
@media(max-width:760px){input,select,textarea{font-size:16px!important}}
.curve{width:100%;touch-action:pan-y;cursor:pointer}
.axis{display:flex;justify-content:space-between;color:var(--mut);font-size:12px}
.cinfo{text-align:center;margin-bottom:0}
@media print{nav,.btn,header .bar{display:none!important}body{background:#fff}.card{break-inside:avoid}}
__HB_ENDE__
cat > /usr/local/bin/haushaltsbuch <<'__HB_ENDE__'
#!/usr/bin/env bash
set -euo pipefail
DATA=/var/lib/haushaltsbuch; BACKUPS=/var/backups/haushaltsbuch
[ "$(id -u)" = 0 ] || { echo "Bitte als root ausführen."; exit 1; }
PHPSVC="php$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')-fpm"
backup() {
  local t out; t=$(mktemp -d); out="$BACKUPS/hb-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
  sqlite3 "$DATA/haushaltsbuch.sqlite" ".backup '$t/haushaltsbuch.sqlite'"
  tar -czf "$out" -C "$t" haushaltsbuch.sqlite -C "$DATA" uploads
  rm -rf "$t"; chmod 600 "$out"
  ls -1t "$BACKUPS"/hb-*.tar.gz | tail -n +8 | xargs -r rm -f
  echo "Backup: $out"
}
case "${1:-}" in
  backup) backup ;;
  restore)
    f=${2:?Backup-Datei angeben}; [ -f "$f" ] || { echo "Nicht gefunden: $f"; exit 1; }
    t=$(mktemp -d); tar -xzf "$f" -C "$t"
    [ "$(sqlite3 "$t/haushaltsbuch.sqlite" 'PRAGMA integrity_check')" = ok ] || { echo "Backup ist beschädigt."; exit 1; }
    backup
    systemctl stop haushaltsbuch-worker "$PHPSVC"
    rm -rf "$DATA/uploads" "$DATA"/haushaltsbuch.sqlite*
    cp -a "$t/haushaltsbuch.sqlite" "$t/uploads" "$DATA/"
    chown -R haushaltsbuch:haushaltsbuch "$DATA"; rm -rf "$t"
    systemctl start "$PHPSVC" haushaltsbuch-worker
    echo "Wiederhergestellt." ;;
  password)
    read -rsp "Neues Passwort: " p; echo
    HB_PASS=$p runuser -u haushaltsbuch --preserve-environment -- php /opt/haushaltsbuch/cli.php password "${2:?Name angeben}" && echo "Geändert." ;;
  status) systemctl --no-pager status nginx "$PHPSVC" haushaltsbuch-worker || true ;;
  logs) tail -n 50 /var/log/haushaltsbuch/*.log ;;
  *) echo "haushaltsbuch {backup|restore DATEI|password NAME|status|logs}" ;;
esac
__HB_ENDE__
chmod 755 /usr/local/bin/haushaltsbuch
cat > /usr/local/sbin/haushaltsbuch-ki <<'__HB_ENDE__'
#!/usr/bin/env bash
# Installiert Ollama (läuft als root). Wird von install.sh oder aus der Weboberfläche gestartet.
set -uo pipefail
STATE=/run/haushaltsbuch-ki
rm -f /var/lib/haushaltsbuch/ki.request
export DEBIAN_FRONTEND=noninteractive
echo running > "$STATE"; chmod 644 "$STATE"

install_ollama() {
  apt-get install -y -q zstd curl || { apt-get update -q && apt-get install -y -q zstd curl; } || return 1
  if { command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1; } || [ -e /dev/kfd ]; then
    curl -fsSL https://ollama.com/install.sh -o /tmp/ollama-install.sh && sh /tmp/ollama-install.sh
    return
  fi
  # Ohne Grafikkarte nur den CPU-Teil entpacken (spart rund 2,4 GB)
  curl -fsSL "https://ollama.com/download/ollama-linux-$(dpkg --print-architecture).tar.zst" \
    | zstd -d | tar -x -C /usr --exclude='*cuda*' --exclude='*mlx*' --exclude='*vulkan*' --exclude='*jetpack*' || return 1
  id ollama >/dev/null 2>&1 || useradd --system --create-home --home-dir /usr/share/ollama --shell /usr/sbin/nologin ollama || return 1
  cat > /etc/systemd/system/ollama.service <<'UNIT'
[Unit]
Description=Ollama
After=network-online.target
[Service]
ExecStart=/usr/bin/ollama serve
User=ollama
Group=ollama
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT
}

start_ollama() {
  mkdir -p /etc/systemd/system/ollama.service.d &&
  printf '[Service]\nEnvironment="OLLAMA_HOST=127.0.0.1:11434"\n' > /etc/systemd/system/ollama.service.d/nur-lokal.conf &&
  systemctl daemon-reload && systemctl enable ollama && systemctl restart ollama || return 1
  for _ in $(seq 30); do curl -fs http://127.0.0.1:11434/api/tags >/dev/null && return 0; sleep 2; done
  return 1
}

if { command -v ollama >/dev/null || install_ollama; } && start_ollama; then
  echo ok > "$STATE"
else
  echo error > "$STATE"; exit 1
fi
__HB_ENDE__
chmod 755 /usr/local/sbin/haushaltsbuch-ki
chown -R root:root "$APP"; chmod -R u=rwX,go=rX "$APP"
chown -R haushaltsbuch:haushaltsbuch "$DATA"; chmod 750 "$DATA"; chmod 700 "$BACKUPS"
printf 'data="%s"\nollama="http://127.0.0.1:11434"\n' "$DATA" > "$ETC/config.ini"; chmod 644 "$ETC/config.ini"
printf 'PORT=%s\n' "$PORT" > "$ETC/install.env"
touch "$LOGDIR/php.log" "$LOGDIR/worker.log"; chown haushaltsbuch:adm "$LOGDIR/php.log" "$LOGDIR/worker.log"
cli() { runuser -u haushaltsbuch -- php "$APP/cli.php" "$@"; }
cli init

if ! cli has-admin; then
  say "Admin-Zugang anlegen"
  ADMIN=${HB_ADMIN:-$(ask "Name des Admins" admin)}
  PASS=${HB_PASS:-}
  if [ -z "$PASS" ]; then
    [ -r /dev/tty ] || die "HB_PASS setzen."
    while :; do
      read -rsp "Passwort (mind. 8 Zeichen): " PASS </dev/tty; echo
      read -rsp "Passwort wiederholen: " PASS2 </dev/tty; echo
      [ "$PASS" = "$PASS2" ] && [ ${#PASS} -ge 8 ] && break
      warn "Zu kurz oder nicht gleich, bitte nochmal."
    done
  fi
  HB_PASS=$PASS runuser -u haushaltsbuch --preserve-environment -- php "$APP/cli.php" admin "$ADMIN"
fi

say "Webserver und Dienste einrichten"
PHPV=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')
cat > "/etc/php/$PHPV/fpm/pool.d/haushaltsbuch.conf" <<POOL
[haushaltsbuch]
user = haushaltsbuch
group = haushaltsbuch
listen = /run/php/haushaltsbuch.sock
listen.owner = www-data
listen.group = www-data
pm = ondemand
pm.max_children = 8
pm.process_idle_timeout = 10m
catch_workers_output = yes
env[PATH] = /usr/local/bin:/usr/bin:/bin
php_admin_value[upload_max_filesize] = 20M
php_admin_value[post_max_size] = 200M
php_admin_value[max_file_uploads] = 20
php_admin_value[memory_limit] = 256M
php_admin_value[date.timezone] = $(cat /etc/timezone 2>/dev/null || echo Europe/Berlin)
php_admin_value[error_log] = $LOGDIR/php.log
php_admin_flag[log_errors] = on
php_admin_flag[display_errors] = off
POOL
IP6=""; [ -e /proc/net/if_inet6 ] && IP6="listen [::]:$PORT;"
cat > /etc/nginx/sites-available/haushaltsbuch <<NGX
server {
    listen $PORT;
    $IP6
    server_name _;
    root $APP/public;
    client_max_body_size 200m;
    location = / { try_files /nichts @app; }
    location = /index.php { try_files /nichts @app; }
    location ~ ^/app\.(js|css)\$ { expires 1h; }
    location / { return 404; }
    location @app {
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $APP/public/index.php;
        fastcgi_pass unix:/run/php/haushaltsbuch.sock;
        fastcgi_read_timeout 120;
    }
}
NGX
ln -sf /etc/nginx/sites-available/haushaltsbuch /etc/nginx/sites-enabled/haushaltsbuch
[ "$PORT" = 80 ] && rm -f /etc/nginx/sites-enabled/default

cat > /etc/systemd/system/haushaltsbuch-worker.service <<UNIT
[Unit]
Description=Haushaltsbuch Bon-Erkennung
After=network.target ollama.service
[Service]
User=haushaltsbuch
Environment=OMP_THREAD_LIMIT=2
ExecStart=/usr/bin/php $APP/worker.php
Restart=always
RestartSec=5
PrivateTmp=true
StandardOutput=append:$LOGDIR/worker.log
StandardError=append:$LOGDIR/worker.log
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/haushaltsbuch-backup.service <<UNIT
[Unit]
Description=Haushaltsbuch Backup
[Service]
Type=oneshot
ExecStart=/usr/local/bin/haushaltsbuch backup
UNIT
cat > /etc/systemd/system/haushaltsbuch-backup.timer <<UNIT
[Unit]
Description=Tägliches Haushaltsbuch Backup
[Timer]
OnCalendar=*-*-* 03:30
Persistent=true
[Install]
WantedBy=timers.target
UNIT
printf '%s/*.log {\n  weekly\n  rotate 4\n  compress\n  missingok\n  notifempty\n  copytruncate\n  su root adm\n}\n' "$LOGDIR" > /etc/logrotate.d/haushaltsbuch
chown root:adm "$LOGDIR"; chmod 775 "$LOGDIR"

cat > /etc/systemd/system/haushaltsbuch-ki.path <<UNIT
[Path]
PathExists=$DATA/ki.request
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/haushaltsbuch-ki.service <<UNIT
[Unit]
Description=Haushaltsbuch KI installieren
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/haushaltsbuch-ki
StandardOutput=append:$LOGDIR/ki.log
StandardError=append:$LOGDIR/ki.log
UNIT
cat > /etc/systemd/system/haushaltsbuch-pull.path <<UNIT
[Path]
PathExists=$DATA/pull.request
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/haushaltsbuch-pull.service <<UNIT
[Unit]
Description=Haushaltsbuch Modell herunterladen
After=ollama.service
[Service]
Type=oneshot
User=haushaltsbuch
ExecStart=/usr/bin/php $APP/cli.php pull
UNIT

[ -e /proc/net/if_inet6 ] || sed -i "/listen \[::\]/d" /etc/nginx/sites-available/default 2>/dev/null || true
nginx -t
systemctl daemon-reload
systemctl enable nginx "php$PHPV-fpm" haushaltsbuch-worker.service haushaltsbuch-backup.timer haushaltsbuch-ki.path haushaltsbuch-pull.path
systemctl restart "php$PHPV-fpm" nginx haushaltsbuch-worker.service haushaltsbuch-backup.timer haushaltsbuch-ki.path haushaltsbuch-pull.path

say "Bon-Erkennung"
SUGGEST=""
if [ "$RAM" -ge 8 ]; then SUGGEST=qwen3-vl:4b; elif [ "$RAM" -ge 5 ]; then SUGGEST=qwen3-vl:2b; fi

echo "Tesseract ist installiert und funktioniert immer."
if [ "$OLD" = 1 ] && [ -z "${HB_OCR:-}" ]; then
  echo "Einstellung zur Erkennung bleibt unverändert."
else
  if [ -n "$SUGGEST" ]; then
    echo "Zusätzlich möglich: Vision-Modell über Ollama (genauer, ohne Grafikkarte langsam). Vorschlag: $SUGGEST"
    WANT=${HB_OCR:-$([ "$(ask 'Vision-Modell installieren? (j/N)' N)" = j ] && echo ollama || echo tesseract)}
  else
    warn "Weniger als 5 GB RAM: es wird nur Tesseract verwendet."
    WANT=${HB_OCR:-tesseract}
  fi
  cli set engine tesseract
  if [ "$WANT" = ollama ]; then
    MODEL=${HB_MODEL:-$(ask "Modell" "${SUGGEST:-qwen3-vl:2b}")}
    NEED=4; [ "$MODEL" = qwen3-vl:2b ] || NEED=5
    if [ "$FREE" -lt "$NEED" ]; then warn "Für $MODEL müssen $NEED GB frei sein. Übersprungen."
    elif /usr/local/sbin/haushaltsbuch-ki && ollama pull "$MODEL"; then cli set model "$MODEL"; cli set engine ollama
    else warn "Ollama oder Modell konnte nicht installiert werden. Es läuft Tesseract; später einfach install.sh mit HB_OCR=ollama erneut starten."
    fi
  fi
fi

apt-get clean

say "Funktion prüfen"
curl -fsS "http://127.0.0.1:$PORT/" | grep -q Haushaltsbuch || die "Die Weboberfläche antwortet nicht."
for s in haushaltsbuch-worker.service haushaltsbuch-ki.path haushaltsbuch-pull.path haushaltsbuch-backup.timer; do
  systemctl is-active --quiet "$s" || warn "Dienst $s läuft nicht (prüfen: systemctl status $s)"
done
IP=$(hostname -I 2>/dev/null | awk '{print $1}')
say "Fertig!  Haushaltsbuch: http://${IP:-SERVER-IP}:$PORT"
echo "Befehle: haushaltsbuch {backup|restore DATEI|password NAME|status|logs}"
