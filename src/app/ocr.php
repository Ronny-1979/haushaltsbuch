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
