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
