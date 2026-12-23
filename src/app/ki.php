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
