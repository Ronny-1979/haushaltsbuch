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
