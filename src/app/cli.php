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
