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
    CREATE TABLE IF NOT EXISTS push(endpoint TEXT PRIMARY KEY, user_id INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS rules(k TEXT PRIMARY KEY, category_id INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS settings(k TEXT PRIMARY KEY, v TEXT NOT NULL);
    ");
    if (!in_array('deleted', array_column(rows('PRAGMA table_info(users)'), 'name'), true))
        db()->exec('ALTER TABLE users ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0');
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

/** PDF wird zu Bildern gerendert, Fotos bleiben wie sie sind. */
function pages(string $file, string $mime, string $tmp): array {
    if ($mime !== 'application/pdf') return [$file];
    run(['pdftoppm', '-r', '200', '-png', '-l', '5', $file, "$tmp/page"]);
    return glob("$tmp/page*.png");
}

/**
 * Bild für die Texterkennung aufbereiten.
 * 'foto': Schatten herausrechnen und am Text gerade drehen. 'scan': nur Kontrast (für saubere Vorlagen).
 */
function prepare(array $src, string $tmp, string $mode, int $width, int $black = 0): array {
    $out = [];
    foreach ($src as $i => $s) {
        $o = "$tmp/$mode$width-$black-$i.png";
        if ($mode === 'scan') {
            run(['convert', $s, '-auto-orient', '-colorspace', 'Gray', '-resize', '1600x', '-deskew', '40%',
                 '-fuzz', '12%', '-trim', '+repage', '-normalize', '-sharpen', '0x1', '-bordercolor', 'white', '-border', '20', $o]);
        } else {
            $flat = "$tmp/flat$i.png";
            if (!is_file($flat)) {
                $base = "$tmp/base$i.png";
                run(['convert', $s, '-auto-orient', '-colorspace', 'Gray', '-resize', '1600x', '+repage', $base]);
                $size = trim(run(['identify', '-format', '%wx%h', $base]));
                // Helligkeit des Papiers schätzen (ohne Schrift) und das Bild dadurch teilen
                run(['convert', $base, '(', '+clone', '-resize', '20%', '-morphology', 'Close', 'Disk:5', '-blur', '0x6', '-resize', "$size!", ')',
                     '+swap', '-compose', 'Divide_Dst', '-composite', $flat]);
            }
            // Winkel nur in der Bildmitte messen, damit Ränder und Untergrund nicht stören
            $angle = (float)run(['convert', $flat, '-shave', '20%x10%', '+repage', '-deskew', '40%', '-format', '%[deskew:angle]', 'info:']);
            run(['convert', $flat, '-level', "$black%,95%", '-background', 'white', '-rotate', (string)round($angle, 2), '+repage',
                 '-resize', "{$width}x", '-bordercolor', 'white', '-border', '20', $o]);
        }
        $out[] = $o;
    }
    return $out;
}

/** Liefert Zeilen [Text, Sicherheit 0-100] aus Tesseract. */
function tesseract_lines(array $images, int $psm = 4): array {
    $lines = [];
    foreach ($images as $img) {
        $tsv = run(['tesseract', $img, 'stdout', '-l', 'deu', '--psm', (string)$psm, 'tsv']);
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

/** Schneidet Untergrund links und rechts weg: Maß sind die Wörter, die sicher gelesen wurden. */
function crop_to_text(array $images): array {
    $out = [];
    foreach ($images as $img) {
        $left = PHP_INT_MAX; $right = 0;
        foreach (explode("\n", run(['tesseract', $img, 'stdout', '-l', 'deu', '--psm', '4', 'tsv'])) as $row) {
            $c = explode("\t", $row);
            if (count($c) < 12 || $c[0] !== '5' || (float)$c[10] < 75 || mb_strlen(trim($c[11])) < 3) continue;
            $left = min($left, (int)$c[6]); $right = max($right, (int)$c[6] + (int)$c[8]);
        }
        [$w, $h] = array_map('intval', explode('x', trim(run(['identify', '-format', '%wx%h', $img]))));
        $pad = (int)($w * 0.03);
        $left = max(0, $left - $pad); $right = min($w, $right + $pad);
        if ($right - $left < $w * 0.3) { $out[] = $img; continue; }
        $o = preg_replace('/\.png$/', '-crop.png', $img);
        run(['convert', $img, '-crop', ($right - $left) . "x$h+$left+0", '+repage', '-bordercolor', 'white', '-border', '20', $o]);
        $out[] = $o;
    }
    return $out;
}

function cents(string $s): int { return (int)round((float)str_replace(',', '.', str_replace(' ', '', $s)) * 100); }

function parse_receipt(array $lines): array {
    $r = ['merchant' => '', 'date' => '', 'total' => 0, 'items' => [], 'totals' => []];
    $pending = null; $done = false;
    $shops = 'REWE|EDEKA|ALDI|LIDL|KAUFLAND|PENNY|NETTO|NORMA|DISKA|ROSSMANN|MÜLLER|ARAL|SHELL|TOOM|OBI|HAGEBAU|BAUHAUS|IKEA|DEICHMANN|KIK|ACTION|TEDI|GLOBUS|KONSUM|DM-DROGERIE|DM';
    $money = '-?\s?\d+\s?[.,]\s?\d{2}';
    foreach ($lines as [$t, $conf]) {
        // Störzeichen vom Untergrund am Zeilenanfang entfernen
        $t = trim(preg_replace('/^(?:(?:[^\p{L}\d\s-]{1,3}|[^\s]?[^\p{L}\d\s-]|\d|\p{L})\s+)+/u', '', trim($t)));
        $tax = preg_match('/(mwst|steuer|brutto|netto.*%|%)/iu', $t);
        if ($r['merchant'] === '' && !$tax && preg_match("/\\b($shops)\\b/iu", $t, $m)) $r['merchant'] = mb_strtoupper($m[1]) === 'DM-DROGERIE' ? 'dm' : mb_convert_case($m[1], MB_CASE_TITLE);
        if ($r['date'] === '' && preg_match('/\b(\d{2})\.(\d{2})\.(20\d{2}|\d{2})\b/', $t, $m)) {
            $y = strlen($m[3]) === 2 ? "20$m[3]" : $m[3];
            if (checkdate((int)$m[2], (int)$m[1], (int)$y)) $r['date'] = "$y-$m[2]-$m[1]";
        }
        // Summenzeile und Zahlart merken: daraus wird später der Gesamtbetrag gewählt
        if (!$tax && preg_match('/(summe|gesamt|zu zahlen|total|betrag|ec-?cash|girocard|kartenzahlung|ec-karte)/iu', $t)) {
            if (preg_match('/(\d+\s?[.,]\s?\d{2})\D{0,4}$/u', $t, $m)) $r['totals'][] = cents($m[1]);
            if (!preg_match('/zwischensumme/iu', $t)) $done = true;
            continue;
        }
        if ($done) continue;
        if (preg_match('/^(\d+)\s*(?:stk\.?\s*)?[x*×]\s*(\d+[.,]\d{2})/iu', $t, $m)) {
            $q = (int)$m[1]; $n = count($r['items']);
            if ($n && $r['items'][$n - 1]['price'] === $q * cents($m[2])) $r['items'][$n - 1]['qty'] = $q;
            else $pending = $q;
            continue;
        }
        if ($tax || preg_match('/(rückgeld|gegeben|\bkg\s*[x×]|[€e]\s?\/\s?kg|eur\/kg|\bS\/N\b)/iu', $t)) continue;
        $qty = null; $name = null;
        // "Name  0,99 € x 2  1,98 A"
        if (preg_match("/^(.*\\p{L}{2}.*?)\\s+\\d+[.,]\\d{1,2}\\s?[^\\d\\s]{0,3}\\s?[x×]\\s?(\\d{1,2})\\D{0,3}\\s+($money)/u", $t, $m)) {
            [$name, $qty, $price] = [$m[1], (int)$m[2], cents($m[3])];
        } elseif (preg_match("/^(.*\\p{L}{2}.*?)\\s+($money)\\s?(-)?\\s?(?:€|EUR)?\\s?[*xX×]?\\s?[A-Za-z0-9]{0,2}\\W{0,3}$/u", $t, $m)) {
            [$name, $price] = [$m[1], cents($m[2])];
            if (($m[3] ?? '') === '-') $price = -abs($price);
        }
        if ($name === null) continue;
        $name = trim(preg_replace('/^[^\p{L}\d]+|[^\p{L}\d.)%]+$/u', '', $name));
        if (preg_match('/^(eur|datum|uhrzeit)$/i', $name)) continue;
        $r['items'][] = ['name' => $name, 'qty' => $qty ?? $pending ?? 1, 'price' => $price, 'unsure' => $conf < 65];
        $pending = null;
    }
    $r['shop'] = $r['merchant'] !== '';
    if ($r['merchant'] === '') foreach ($lines as [$t, $c]) if ($c >= 40 && preg_match('/\p{L}{3}/u', $t)) { $r['merchant'] = mb_substr(trim($t), 0, 40); break; }
    return $r;
}

/** Passt die Artikelsumme zu einem gelesenen Betrag? Tesseract verschluckt gern die erste Ziffer (81,19 -> 1,19). */
function total_fits(int $sum, array $totals): bool {
    foreach ($totals as $t)
        if ($t === $sum || ($t >= 100 && $sum > $t && str_ends_with((string)$sum, (string)$t))) return true;
    return false;
}

function same_item(string $a, string $b): bool {
    $key = fn($n) => preg_replace('/[^a-zäöü]/u', '', mb_strtolower($n));
    similar_text($key($a), $key($b), $same);
    return $same > 60;
}

/** Jeder Artikel bekommt den Preis, den die meisten Durchläufe gelesen haben. */
function vote_prices(array $pass, array $all): array {
    foreach ($pass['items'] as &$item) {
        $seen = [];
        foreach ($all as $other) foreach ($other['items'] as $o)
            if (same_item($o['name'], $item['name']) && $o['qty'] == $item['qty']) $seen[] = $o['price'];
        $count = array_count_values($seen);
        arsort($count);
        if ($count && reset($count) > ($count[$item['price']] ?? 0)) $item['price'] = (int)array_key_first($count);
    }
    unset($item);
    return $pass;
}

/** Ergänzt einen fehlenden Artikel aus einem anderen Durchlauf, wenn die Summe damit genau passt. */
function fill_gap(array $pass, array $all, array $totals): ?array {
    $sum = array_sum(array_column($pass['items'], 'price'));
    if ($sum <= 0 || !$totals) return null;
    foreach ($all as $other) foreach ($other['items'] as $item) {
        // schon vorhanden (gleicher Name oder gleicher Preis) zählt nicht als fehlend
        foreach ($pass['items'] as $have)
            if (same_item($item['name'], $have['name']) || $item['price'] === $have['price']) continue 2;
        if ($item['price'] > 0 && total_fits($sum + $item['price'], $totals)) {
            $pass['items'][] = ['unsure' => true] + $item;
            return [$sum + $item['price'], $pass];
        }
    }
    return null;
}

/**
 * Mehrere Durchläufe, bis die Summe der Artikel zum Gesamtbetrag passt.
 * Passt nichts, gilt der am häufigsten gelesene Betrag; er darf nicht kleiner als der teuerste Artikel sein.
 */
function read_receipt(array $src, string $tmp): array {
    $passes = []; $lines = []; $totals = []; $best = null; $total = 0;
    // [Aufbereitung, Breite, Schwarzwert, Tesseract-Seitenmodus, Untergrund abschneiden]
    foreach ([['foto', 1100, 20, 4, false], ['foto', 1100, 30, 6, true], ['scan', 1600, 0, 4, false], ['foto', 1100, 0, 6, true]] as [$mode, $width, $black, $psm, $crop]) {
        $images = prepare($src, $tmp, $mode, $width, $black);
        if ($crop) $images = crop_to_text($images);
        $l = tesseract_lines($images, $psm);
        $p = parse_receipt($l) + ['images' => $images];
        $passes[] = $p;
        $lines = array_merge($lines, $l);
        $totals = array_merge($totals, $p['totals']);
        foreach ($passes as $c) {
            $sum = array_sum(array_column($c['items'], 'price'));
            if ($sum > 0 && total_fits($sum, $totals)) { $total = $sum; $best = $c; break 2; }
        }
        // Durchläufe zusammenführen: Preise abstimmen, dann einen fehlenden Artikel ergänzen
        foreach (count($passes) > 1 ? $passes : [] as $c) {
            $c = vote_prices($c, $passes);
            $sum = array_sum(array_column($c['items'], 'price'));
            if ($sum > 0 && total_fits($sum, $totals)) { $total = $sum; $best = $c; break 2; }
            if ($filled = fill_gap($c, $passes, $totals)) { [$total, $best] = $filled; break 2; }
        }
    }
    if (!$best) {
        $max = 0;
        foreach ($passes as $p) foreach ($p['items'] as $i) $max = max($max, $i['price']);
        $count = array_count_values(array_filter($totals, fn($c) => $c >= $max && $c > 0));
        arsort($count);
        $total = (int)(array_key_first($count) ?? 0);
        // Artikel aus dem Durchlauf nehmen, der dem Gesamtbetrag am nächsten kommt
        $sum = fn($p) => array_sum(array_column($p['items'], 'price'));
        usort($passes, fn($a, $b) => $total ? abs($total - $sum($a)) <=> abs($total - $sum($b)) : count($b['items']) <=> count($a['items']));
        $best = $passes[0];
    }
    if (!$best['shop']) foreach ($passes as $p) if ($p['shop']) { $best['merchant'] = $p['merchant']; break; }
    foreach (['merchant', 'date'] as $k) if ($best[$k] === '') foreach ($passes as $p) if ($p[$k] !== '') { $best[$k] = $p[$k]; break; }
    $note = !$total ? 'Gesamtbetrag nicht sicher erkannt, bitte vom Bon abtippen.'
          : ($best['items'] && array_sum(array_column($best['items'], 'price')) !== $total ? 'Die Artikel ergeben nicht den Gesamtbetrag, bitte prüfen.' : '');
    return ['merchant' => $best['merchant'], 'date' => $best['date'], 'total' => $total, 'items' => $best['items'],
            'note' => $note, 'images' => $best['images'], 'lines' => $lines];
}

function ollama(array $images): array {
    // Kleinere Bilder rechnen deutlich schneller, der leere Rand fällt vorher weg.
    $images = array_map(function ($img) {
        $small = preg_replace('/\.png$/', '-ki.png', $img);
        run(['convert', $img, '-resize', '900x1600>', $small]);
        return $small;
    }, crop_to_text($images));
    $cores = max(1, (int)shell_exec('nproc 2>/dev/null'));
    $schema = ['type' => 'object', 'required' => ['merchant', 'date', 'total', 'items'], 'properties' => [
        'merchant' => ['type' => 'string'], 'date' => ['type' => 'string'], 'total' => ['type' => 'number'],
        'items' => ['type' => 'array', 'items' => ['type' => 'object', 'required' => ['name', 'qty', 'price'],
            'properties' => ['name' => ['type' => 'string'], 'qty' => ['type' => 'number'], 'price' => ['type' => 'number']]]]]];
    $body = json_encode(['model' => setting('model'), 'stream' => false, 'think' => false, 'format' => $schema,
        'options' => ['temperature' => 0, 'num_ctx' => 8192, 'num_thread' => $cores],
        'messages' => [['role' => 'user', 'images' => array_map(fn($i) => base64_encode(file_get_contents($i)), $images),
        'content' => 'Lies diesen deutschen Kassenzettel. merchant: Laden. date: JJJJ-MM-TT. total: Endsumme in Euro. items: jede Position mit Name, Menge und Zeilenpreis in Euro (Rabatte und Pfandrückgabe negativ). Erfinde nichts.']]]);
    $res = @file_get_contents((cfg('ollama') ?: 'http://127.0.0.1:11434') . '/api/chat', false, stream_context_create(['http' =>
        ['method' => 'POST', 'header' => 'Content-Type: application/json', 'content' => $body, 'timeout' => 7200]]));
    if ($res === false) throw new RuntimeException('KI nicht erreichbar oder nach 2 Stunden nicht fertig');
    $d = json_decode(json_decode($res, true)['message']['content'] ?? '', true);
    if (!is_array($d) || !is_array($d['items'] ?? null)) throw new RuntimeException('Ollama lieferte keine verwertbare Antwort');
    return $d;
}

function process_receipt(array $rec): array {
    $tmp = sys_get_temp_dir() . '/hb' . bin2hex(random_bytes(6));
    mkdir($tmp, 0700);
    try {
        $r = read_receipt(pages(cfg('data') . '/uploads/' . $rec['file'], $rec['mime'], $tmp), $tmp);
        ['images' => $images, 'lines' => $lines] = $r;
        unset($r['images'], $r['lines']);
        $r['engine'] = 'Tesseract';
        if (setting('engine') === 'ollama' && setting('model') !== '') {
            $start = time();
            set_setting('ki_run', $rec['id'] . ':' . $start);
            try {
                $o = ollama($images);
                set_setting('ki_seconds', (string)(time() - $start)); // Schätzwert für den nächsten Bon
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
            } catch (Throwable $e) { $r['note'] = $e->getMessage() . ' – Tesseract verwendet.'; error_log($e->getMessage()); }
            $r['note'] = trim(($r['note'] ?? '') . ' Rechenzeit der KI: ' . max(1, (int)round((time() - $start) / 60)) . ' Min.');
        }
        foreach ($r['items'] as &$i) $i['category_id'] = guess_category($i['name']);
        unset($i);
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
cat > "$APP/push.php" <<'__HB_ENDE__'
<?php
declare(strict_types=1);

/* Web-Push ohne Inhalt: Der Server weckt nur das Gerät, den Text zeigt sw.js selbst. */

function b64u(string $s): string { return rtrim(strtr(base64_encode($s), '+/', '-_'), '='); }

/** Schlüsselpaar dieser Installation, wird beim ersten Mal erzeugt. */
function push_keys(): array {
    if (setting('vapid_pem') === '') {
        $k = openssl_pkey_new(['curve_name' => 'prime256v1', 'private_key_type' => OPENSSL_KEYTYPE_EC]);
        if (!$k || !openssl_pkey_export($k, $pem)) throw new RuntimeException('Schlüssel konnte nicht erzeugt werden');
        $ec = openssl_pkey_get_details($k)['ec'];
        $pub = "\x04" . str_pad($ec['x'], 32, "\0", STR_PAD_LEFT) . str_pad($ec['y'], 32, "\0", STR_PAD_LEFT);
        q('INSERT OR IGNORE INTO settings(k,v) VALUES(?,?)', ['vapid_pub', b64u($pub)]);
        q('INSERT OR IGNORE INTO settings(k,v) VALUES(?,?)', ['vapid_pem', $pem]);
    }
    return ['pem' => setting('vapid_pem'), 'pub' => setting('vapid_pub')];
}

/** Nur die bekannten Push-Dienste von Apple, Google, Mozilla und Microsoft. */
function push_endpoint_ok(string $url): bool {
    $u = parse_url($url);
    return ($u['scheme'] ?? '') === 'https' && !isset($u['user']) && !isset($u['port'])
        && preg_match('/(^|\.)(push\.apple\.com|fcm\.googleapis\.com|push\.services\.mozilla\.com|notify\.windows\.com)$/', $u['host'] ?? '') === 1;
}

function push_token(string $audience, string $pem): string {
    $data = b64u('{"typ":"JWT","alg":"ES256"}') . '.' . b64u(json_encode(['aud' => $audience, 'exp' => time() + 43200,
        'sub' => 'https://github.com/Ronny-1979/haushaltsbuch'], JSON_UNESCAPED_SLASHES));
    if (!openssl_sign($data, $der, $pem, OPENSSL_ALGO_SHA256)) throw new RuntimeException('Signieren fehlgeschlagen');
    // DER (30 len 02 n R 02 n S) in die 64 Bytes R||S umwandeln
    $o = ord($der[1]) & 0x80 ? 3 : 2; $raw = '';
    for ($i = 0; $i < 2; $i++) {
        $n = ord($der[$o + 1]);
        $raw .= str_pad(ltrim(substr($der, $o + 2, $n), "\0"), 32, "\0", STR_PAD_LEFT);
        $o += 2 + $n;
    }
    return $data . '.' . b64u($raw);
}

/** Schickt allen Geräten einer Person die Meldung. Liefert, wie viele angenommen wurden. */
function push_send(int $user): int {
    $sent = 0;
    foreach (rows('SELECT endpoint FROM push WHERE user_id=?', [$user]) as ['endpoint' => $url]) {
        $keys = push_keys();
        $u = parse_url($url);
        $audience = $u['scheme'] . '://' . $u['host'] . (isset($u['port']) ? ':' . $u['port'] : '');
        @file_get_contents($url, false, stream_context_create(['http' => ['method' => 'POST', 'timeout' => 10, 'ignore_errors' => true,
            'follow_location' => 0, 'content' => '', 'header' => "Authorization: vapid t=" . push_token($audience, $keys['pem']) . ", k={$keys['pub']}\r\n"
            . "TTL: 86400\r\nUrgency: high\r\nContent-Length: 0"]]));
        $code = preg_match('#^HTTP/\S+ (\d+)#', $http_response_header[0] ?? '', $m) ? (int)$m[1] : 0;
        if ($code >= 200 && $code < 300) $sent++;
        elseif ($code === 404 || $code === 410) q('DELETE FROM push WHERE endpoint=?', [$url]);
        else error_log("Benachrichtigung abgelehnt (HTTP $code) von {$u['host']}");
        unset($http_response_header);
    }
    return $sent;
}
__HB_ENDE__
cat > "$APP/public/sw.js" <<'__HB_ENDE__'
self.addEventListener('push',e=>e.waitUntil(self.registration.showNotification('Haushaltsbuch',
  {body:'Dein Kassenzettel ist ausgewertet. Tippen zum Prüfen.',icon:'icon-192.png',tag:'bon'})));
self.addEventListener('notificationclick',e=>{e.notification.close();
  e.waitUntil(clients.matchAll({type:'window',includeUncontrolled:true}).then(list=>{
    if(!list.length)return clients.openWindow('/?open=bon');
    list[0].postMessage('bon');return list[0].focus()}))});
__HB_ENDE__
cat > "$APP/worker.php" <<'__HB_ENDE__'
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
  <div class="card"><h2>Bons</h2>${receipts.map(r=>`<div class="row bon"><span><b>${esc(r.result?.merchant||'Bon '+r.id)}</b><br><span class="mut">${de(r.created.slice(0,10))} · ${STATUS[r.status]}${r.ki?` · KI rechnet seit ${r.ki.since} Min., ${r.ki.usual?`der letzte Bon brauchte etwa ${r.ki.usual} Min.`:'Schätzung gibt es ab dem zweiten Bon'}`:''}${r.error?' · '+esc(r.error):''}</span></span><span class="bar">${r.status==='ready'?`<button class="btn p" data-review="${r.id}">Prüfen</button>`:''}${r.status==='error'?`<button class="btn" data-retry="${r.id}">Nochmal</button><button class="btn" data-manual="${r.id}">Von Hand</button>`:''}<a class="btn" href="?a=receipt_file&id=${r.id}" target="_blank">Bild</a>${r.status!=='saved'?`<button class="btn d" data-rdel="${r.id}">Löschen</button>`:''}</span></div>`).join('')||'<p class="mut">Noch kein Bon hochgeladen.</p>'}</div>`}
function year(){return `<div class="tiles"><div class="card"><div class="mut">${month.slice(0,4)} bezahlt, alle zusammen</div><div class="big">${eur(D.year)}</div></div><div class="card"><div class="mut">Schnitt der letzten Monate mit Ausgaben</div><div class="big">${eur((a=>a.length?sum(a.map(v=>({total:v})))/a.length:0)(Object.values(D.history).filter(v=>v)))}</div></div></div>
  <div class="card"><h2>12 Monate</h2>${bars(12)}</div><div class="card"><h2>Top-Läden ${month.slice(0,4)}</h2>${D.merchants.map(m=>`<button class="row" data-shop="${esc(m.name)}"><span>${esc(m.name)} <span class="mut">${m.n}×</span></span><b>${eur(m.total)}</b></button>`).join('')||'<p class="mut">Noch nichts.</p>'}</div>
  <div class="bar"><a class="btn" href="?a=csv&period=${month}">CSV Monat</a><a class="btn" href="?a=csv&period=${month.slice(0,4)}">CSV Jahr</a><button class="btn" data-print>Drucken / PDF</button></div>`}
function more(){const catOpts=D.categories.map(c=>`<option value="${c.id}">${esc((c.parent?'– ':'')+c.name)}</option>`).join('');
  return `<div class="two"><section class="card"><h2>Wiederkehrende Ausgaben</h2>${D.recurring.map(r=>`<div class="row"><span>${esc(r.merchant)}<br><span class="mut">am ${r.day}. · ${esc(user(r.paid_by).name)}</span></span><span class="bar"><b>${eur(r.total)}</b><button class="btn d" data-recdel="${r.id}">Beenden</button></span></div>`).join('')}
  <form data-form="recurring_save"><label>Empfänger<input name="merchant" required placeholder="Miete"></label><label>Betrag in €<input name="total" required inputmode="decimal"></label><label>Tag im Monat<input name="day" type="number" min="1" max="31" value="1"></label><label>Kategorie<select name="category_id">${catOpts}</select></label><label>Bezahlt von<select name="paid_by">${D.users.filter(u=>u.active).map(u=>`<option value="${u.id}" ${u.id==D.me.id?'selected':''}>${esc(u.name)}</option>`).join('')}</select></label><button class="btn p">Anlegen</button></form></section>
  ${D.me.admin?`<section class="card"><h2>Kategorie anlegen</h2><form data-form="category_save"><label>Name<input name="name" required></label><label>Unterkategorie von<select name="parent"><option value="">– eigene Hauptkategorie –</option>${D.categories.filter(c=>!c.parent).map(c=>`<option value="${c.id}">${esc(c.name)}</option>`).join('')}</select></label><label>Symbol (Emoji)<input name="icon"></label><label>Farbe<input type="color" name="color" value="#0f6b52"></label><button class="btn p">Anlegen</button></form></section>`:''}
  ${D.me.admin?`<section class="card"><h2>Personen</h2>${D.users.filter(u=>!u.deleted).map(u=>`<button class="row" data-user="${u.id}"><span>${esc(u.avatar)} ${esc(u.name)}${u.active?'':' (deaktiviert)'}</span><b class="mut">ändern</b></button>`).join('')}<div class="actions"><button class="btn p" data-user="0">Person hinzufügen</button></div></section>
  <section class="card" id="ki"><h2>Bon-Erkennung</h2><p class="mut">Lädt …</p></section>`:''}
  <section class="card"><h2>Mein Konto</h2><form data-form="password"><label>Neues Passwort<input type="password" name="pass" minlength="8" required autocomplete="new-password"></label><button class="btn">Ändern</button></form>${pushBox()}<div class="actions"><button class="btn" data-theme>Design: ${DESIGN[design]}</button><button class="btn d" data-logout>Abmelden</button></div></section></div>`}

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

// Benachrichtigung, wenn ein Bon fertig ist (nur über https; am iPhone nur vom Home-Bildschirm aus)
const canPush=isSecureContext&&'serviceWorker' in navigator&&'PushManager' in window&&'Notification' in window;
let pushSub=null;
const keyBytes=k=>Uint8Array.from(atob(k.replace(/-/g,'+').replace(/_/g,'/')),c=>c.charCodeAt(0));
function pushBox(){
  if(!canPush)return `<p class="mut">Benachrichtigung bei fertigem Bon: Seite über die https-Adresse öffnen. Am iPhone zuerst „Zum Home-Bildschirm“ hinzufügen und von dort starten.</p>`;
  return `<p class="mut">Meldung, wenn dein Bon fertig ist, auf diesem Gerät: <b>${pushSub?'an':'aus'}</b></p><div class="bar"><button type="button" class="btn" data-push>${pushSub?'Ausschalten':'Einschalten'}</button>${pushSub?'<button type="button" class="btn" data-pushtest>Test senden</button>':''}</div>`}
async function initPush(){if(!canPush)return;const reg=await navigator.serviceWorker.register('sw.js');
  const s=Notification.permission==='granted'?await reg.pushManager.getSubscription():null;
  if(s){await api('push_subscribe',{endpoint:s.endpoint});pushSub=s;if(view==='more')render()}}
async function togglePush(){
  if(pushSub){await api('push_unsubscribe',{endpoint:pushSub.endpoint});await pushSub.unsubscribe();pushSub=null}
  else{if(await Notification.requestPermission()!=='granted')throw new Error('Benachrichtigungen sind für diese Seite nicht erlaubt. Bitte in den Einstellungen des Geräts erlauben.');
    const reg=await navigator.serviceWorker.ready;
    const s=await reg.pushManager.subscribe({userVisibleOnly:true,applicationServerKey:keyBytes(D.push_key)});
    await api('push_subscribe',{endpoint:s.endpoint});pushSub=s}
  render()}
// Aus der Meldung direkt zum neuesten eigenen Bon, der geprüft werden will
async function openReview(){if(dlg.open)return;await show('scan');
  const r=receipts.filter(x=>x.status==='ready'&&x.user_id==D.me.id).sort((a,b)=>b.id-a.id)[0];
  if(r)$(`[data-review="${r.id}"]`)?.click()}
if('serviceWorker' in navigator)navigator.serviceWorker.addEventListener('message',ev=>{if(ev.data==='bon'&&D)openReview().catch(e=>alert(e.message))});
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
  dlg.className='';dlg.innerHTML=`<form data-form="user_save"><h2>${u.id?'Person ändern':'Neue Person'}</h2><input type="hidden" name="id" value="${u.id}"><label>Name<input name="name" value="${esc(u.name)}" required></label><label>Passwort ${u.id?'(leer = unverändert)':''}<input type="password" name="pass" autocomplete="new-password"></label><label>Avatar (Emoji)<input name="avatar" value="${esc(u.avatar)}"></label><label>Farbe<input type="color" name="color" value="${esc(u.color)}"></label><label><input type="checkbox" name="active" ${u.active?'checked':''}>Aktiv</label><div class="actions">${u.id&&u.id!=D.me.id?`<button type="button" class="btn d" data-udel="${u.id}">Löschen</button>`:''}<button type="button" class="btn" data-close>Abbrechen</button><button class="btn p">Speichern</button></div></form>`;dlg.showModal()}
const upload=guard(async files=>{if(!files.length)return;const fd=new FormData();for(const f of files)fd.append('files[]',f);const r=await api('upload',fd);if(r.problems.length)alert(r.problems.join('\n'));view='scan';await load()});

document.addEventListener('click',guard(async ev=>{const b=ev.target.closest('button');if(!b)return;const d=b.dataset;
  if('close' in d)dlg.close();
  else if(d.v)await show(d.v);
  else if('push' in d)await togglePush();
  else if('pushtest' in d){const r=await api('push_test',{});if(!r.sent)throw new Error('Der Push-Dienst hat die Meldung nicht angenommen. Bitte aus- und wieder einschalten.')}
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
  else if(d.udel){if(confirm(user(d.udel).name+' löschen?\n\nBisherige Ausgaben bleiben erhalten, wiederkehrende Ausgaben dieser Person werden beendet.')){await api('user_delete',{id:+d.udel});dlg.close();await load()}}
  else if(d.recdel){if(confirm('Diese wiederkehrende Ausgabe beenden?')){await api('recurring_delete',{id:+d.recdel});await load()}}
  else if(d.user!==undefined)userForm(d.user);
  else if('kiinstall' in d){await api('ki_install',{});await ki()}
  else if(d.kipull){await api('ki_pull',{model:d.kipull});await ki()}
  else if(d.kiuse!==undefined){await api('ki_use',{model:d.kiuse});await load()}
  else if(d.kidel){if(confirm('Modell '+d.kidel+' löschen?')){await api('ki_delete',{model:d.kidel});await load()}}
  else if('print' in d)print();
  else if('theme' in d){design={'':'light',light:'dark',dark:''}[design];document.documentElement.className=design;try{localStorage.setItem('design',design)}catch{}render()}
  else if('logout' in d){if(pushSub)await api('push_unsubscribe',{endpoint:pushSub.endpoint});await api('logout',{});location.reload()}
}));
let wait;
document.addEventListener('input',ev=>{const f=ev.target.closest('#search');if(!f)return;filter=Object.fromEntries(new FormData(f));clearTimeout(wait);wait=setTimeout(guard(search),250)});
document.addEventListener('change',ev=>{if('up' in ev.target.dataset)upload(ev.target.files)});
for(const t of ['dragover','dragleave','drop'])document.addEventListener(t,ev=>{const z=ev.target.closest?.('#drop');ev.preventDefault();if(!z)return;z.classList.toggle('over',t==='dragover');if(t==='drop')upload(ev.dataTransfer.files)});
document.addEventListener('submit',guard(async ev=>{const f=ev.target,a=f.dataset.form;if(f.id==='search'){ev.preventDefault();return}if(!a)return;ev.preventDefault();
  const b=Object.fromEntries(new FormData(f));if('total' in b){b.total=cents(b.total);if(!b.total)throw new Error('Bitte einen Betrag eingeben')}
  await api(a,b);dlg.close();await load();if(a==='password')alert('Passwort geändert')}));
matchMedia('(max-width:760px)').addEventListener('change',()=>D&&render());
load().then(async()=>{initPush().catch(()=>{});
  if(new URLSearchParams(location.search).get('open')==='bon'){history.replaceState(null,'','/');await openReview()}}).catch(e=>{if(!$('#login'))$('#root').innerHTML=`<p class="login err">${esc(e.message)}</p>`});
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
.login{max-width:360px;width:calc(100% - 32px);margin:12vh auto}
p.login{padding:0 16px}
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
cat > "$APP/public/favicon.svg" <<'__HB_ENDE__'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><defs><linearGradient id="gf7b24a" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#f7b24a"/><stop offset="1" stop-color="#e2761b"/></linearGradient></defs><rect width="512" height="512" fill="url(#gf7b24a)"/><path d="M256 82L438 236V410Q438 434 414 434H98Q74 434 74 410V236Z" fill="#fff" stroke="#fff" stroke-width="20" stroke-linejoin="round"/><g fill="#0f6b52"><rect x="146" y="304" width="52" height="86" rx="12"/><rect x="230" y="256" width="52" height="134" rx="12"/><rect x="314" y="206" width="52" height="184" rx="12"/></g></svg>
__HB_ENDE__
cat > "$APP/public/manifest.json" <<'__HB_ENDE__'
{"name":"Haushaltsbuch","short_name":"Haushaltsbuch","start_url":"/","display":"standalone","background_color":"#f4f5f2","theme_color":"#f4f5f2",
 "icons":[{"src":"icon-192.png","sizes":"192x192","type":"image/png"},{"src":"icon-512.png","sizes":"512x512","type":"image/png"}]}
__HB_ENDE__
base64 -d > "$APP/public/apple-touch-icon.png" <<'__HB_ENDE__'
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
__HB_ENDE__
base64 -d > "$APP/public/icon-192.png" <<'__HB_ENDE__'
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
YII=
__HB_ENDE__
base64 -d > "$APP/public/icon-512.png" <<'__HB_ENDE__'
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
msAlCt8/M8KRlYA2mDnMV0znUSw3SZ3ZBzfTjomvtjvFpLjFujz4YUtupoW+QZtNYJ/PsMqsU2G/
QerWvZLGTzgAABAASURBVA82S/2MSfCiwP15xJnq33wghn+g+vgYLko8he6uKM06L9N68Bd6be38
Uos9dabIed3xHA+rZzndJFOHepcvV3eT+pMHWWV8INO8TDdbOSFRLNbc+4WyVq82oPQ3R01Kk3Zg
HmzOtc0LvXpjyYOXZSPju6vCd5kfterbGZ2k9PdvMklmDtNVtgorkhf32idrU2ex9xIBKe4O1p9O
AO7ImixnZ2Dk5z7k3+HMYS2smc4GY80AUXiKOqUUzk2KM8UUCc4C06VOX6/HPWCf2KSVRZlzvvDG
H1MJ4i/UsZuZN5r5NkmlgZ1tEkzpdG1s1IexKpOwpbiB6JItXm6BUqH3NqbaTLMe7Ayy9FATMk2E
d+YTg6t4mFsDr3RbffKWVicXjl4N3+09Mzgo8wevXUO93piV2nkudzIyBnI+aIYNmg0qmon14pgA
7GydP+21sLKaR2PhsPl9deby697cZ577XTrnPFjP0xCqDyt1BFleu3P4BGa6yW3g6p7606nSRVFG
ANoXSYZVp93DmR24D2ZMstCEhxzpmsudUk5dNiHtTDFFgFeORYHvn+cGIqmpfVVpr5Xmi7zQJMlA
Mme5SXZwivLmtMmOXBirXHzkxcOUrvqPj2AEFEqXQNrx4e21Ed7igZshPMiZaZn9Uub4fqDwjnko
w8V/mK6JaIlnPKuLefiLgp1K7vURz1fe2ao1SRmvYgLTCk4x5x9OCtzFsyydf6JLeKp0g58Ewim6
R3FF8UM1S18JaD339KtJ+sp3Fa0uS80HTRJy/2yqsris1cUrFKceL8rhIz2uiX8H0CrEy8frcx51
JO6ckpZ6KcdBuh9niOQ339SfhL4PTiy8yO4lqF755oXOoG9keUyyQ8mK9t6PCzh5lV1FwKhSyk8w
bSIcEmXLa3qdpeFLALWkyeXI/czormO16SmO79q3by4qKZgC6sMMOfFaQrMS09q8ME+GU0ShZnhY
H7k4AhsgUO5ls54RHu9su2zRKY4HhsJRJznR0XMo3JnNk4bxR4m1e1BE/JS1XDLpwnmKBMcTL15w
X0iIaPSvcQOvldvGDzsJP7715Xg2clsfK/c6hUUAvs6icgSSvErrvEefrLVvbhjLN6kCe2q8u8F3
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
TkSuQmCC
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
    location ~ ^/(sw\\.js|favicon\\.svg|manifest\\.json|apple-touch-icon\\.png|icon-(192|512)\\.png)\$ { expires 1h; }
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
