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
