<?php
declare(strict_types=1);

set_error_handler(static function (int $no, string $str, string $file = '', int $line = 0): bool {
    if ($no & (E_DEPRECATED | E_USER_DEPRECATED)) {
        return true;
    }
    if (!(error_reporting() & $no)) {
        return true;
    }
    throw new ErrorException($str, 0, $no, $file, $line);
});

$path = dirname(__DIR__);
$dataDir = $path . '/data';
$secretsDir = $path . '/secrets';
$scriptsDir = $path . '/scripts';
$stateFile = $dataDir . '/state.json';
$resyncFile = $dataDir . '/resync.json';
$lockFile = $dataDir . '/usb.lock';
$pveHost = getenv('PVE_HOST') ?: '';
$pveUser = getenv('PVE_USER') ?: 'usbipctl';
$pveSshUser = getenv('PVE_SSH_USER') ?: 'root';
$clientToken = getenv('CLIENT_TOKEN') ?: '';

$registryPath = $dataDir . '/registry.json';
$statePath = $dataDir . '/state.json';
$lockPath = $dataDir . '/usb.lock';
$resyncPath = $dataDir . '/resync.json';

$rawSshKey = getenv('SSH_KEY_PATH') ?: '/run/secrets/usbip_key';
$sshKey = str_starts_with($rawSshKey, './') ? $path . '/' . substr($rawSshKey, 2) : $rawSshKey;

$rawKnownHosts = getenv('SSH_KNOWN_HOSTS') ?: '/run/secrets/known_hosts';
$knownHosts = str_starts_with($rawKnownHosts, './') ? $path . '/' . substr($rawKnownHosts, 2) : $rawKnownHosts;

$panelToken = getenv('PANEL_TOKEN') ?: '';

if (!is_dir($dataDir)) {
    @mkdir($dataDir, 0777, true);
}
@chmod($dataDir, 0777);

function read_json(string $path, array $default): array {
    if (!is_file($path)) {
        return $default;
    }
    $raw = @file_get_contents($path);
    $data = json_decode($raw ?: '', true);
    return is_array($data) ? $data : $default;
}

function write_json_atomic(string $path, array $data): void {
    $payload = json_encode($data, JSON_PRETTY_PRINT | JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    if ($payload === false) {
        throw new RuntimeException("json_encode failed for {$path}");
    }
    $tmp = $path . '.tmp.' . getmypid();
    if (@file_put_contents($tmp, $payload . "\n", LOCK_EX) === false || !@rename($tmp, $path)) {
        @unlink($tmp);
        throw new RuntimeException("cannot write {$path} (data dir not writable?)");
    }
}

function default_registry(): array {
    return [
        'profiles' => ['daily', 'reports', 'cold'],
        'tokens'   => new stdClass(),
    ];
}

function default_state(): array {
    return [
        'generation'      => 1,
        'applied_profile' => null,
        'server' => [
            'status'          => 'unknown',
            'last_ok_at'      => null,
            'last_attempt_at' => null,
            'last_error'      => null,
            'match_count'     => 0,
        ],
        'client' => [
            'status'              => 'unknown',
            'last_seen_at'        => null,
            'last_sync_at'        => null,
            'last_ack_generation' => 0,
            'attached_count'      => 0,
            'last_error'          => null,
        ],
    ];
}

function send_json(array $payload, int $code = 200): never {
    http_response_code($code);
    header('Content-Type: application/json; charset=utf-8');
    echo json_encode($payload, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    exit;
}

function run_ssh(string $remoteCmd, string $pveHost, string $sshUser, string $sshKey, string $knownHosts): array {
    if ($pveHost === '') {
        return [1, '', 'PVE_HOST is not configured'];
    }
    $cmd = [
        'ssh',
        '-o', 'BatchMode=yes',
        '-o', 'ConnectTimeout=5',
        '-o', 'UserKnownHostsFile=' . $knownHosts,
        '-o', 'StrictHostKeyChecking=accept-new',
        '-i', $sshKey,
        $sshUser . '@' . $pveHost,
        $remoteCmd,
    ];
    $spec = [
        0 => ['pipe', 'r'],
        1 => ['pipe', 'w'],
        2 => ['pipe', 'w'],
    ];
    $proc = proc_open($cmd, $spec, $pipes);
    if (!is_resource($proc)) {
        return [1, '', 'Failed to launch ssh process'];
    }
    fclose($pipes[0]);
    $stdout = stream_get_contents($pipes[1]) ?: '';
    $stderr = stream_get_contents($pipes[2]) ?: '';
    fclose($pipes[1]);
    fclose($pipes[2]);
    $code = proc_close($proc);
    return [$code, trim($stdout), trim($stderr)];
}

function parse_snapshot(string $out): array {
    $devices = [];
    $bound = [];
    foreach (explode("\n", $out) as $line) {
        $line = trim($line);
        if ($line === '') {
            continue;
        }
        if (str_starts_with($line, 'BOUND:')) {
            $bound[] = substr($line, strlen('BOUND:'));
            continue;
        }
        $parts = explode("\t", $line);
        if (count($parts) === 3) {
            [$busid, $vidpid, $serial] = $parts;
            $busid = trim($busid, " '\"");
            $key = $vidpid . ':' . $serial;
            $devices[$key] = [
                'id'      => $key,
                'busid'   => $busid,
                'vid_pid' => $vidpid,
                'serial'  => $serial,
            ];
        }
    }
    return [$devices, $bound];
}

function check_client_auth(string $clientToken): bool {
    if ($clientToken === '') {
        return true;
    }
    $hdr = $_SERVER['HTTP_X_CLIENT_TOKEN'] ?? '';
    $q = $_GET['token'] ?? '';
    return hash_equals($clientToken, $hdr) || hash_equals($clientToken, $q);
}

function with_resync(array $state, string $path): array {
    $resync = read_json($path, []);
    $state['resync'] = $resync ?: null;
    $state['resync_requested'] = $resync !== [] && (int)($state['client']['resync_ack'] ?? 0) < (int)$resync['seq'];
    return $state;
}

$requestResync = static function () use ($pveHost, $pveSshUser, $sshKey, $knownHosts, $statePath, $resyncPath): ?int {
    [$code, $out] = run_ssh('snapshot', $pveHost, $pveSshUser, $sshKey, $knownHosts);
    if ($code !== 0) {
        return null;
    }
    [, $bound] = parse_snapshot($out);
    $seq = (int)(microtime(true) * 1000);
    write_json_atomic($resyncPath, ['seq' => $seq, 'bound' => $bound]);
    $state = read_json($statePath, default_state());
    $state['server']['match_count'] = count($bound);
    write_json_atomic($statePath, $state);
    return $seq;
};

$action = $_GET['action'] ?? 'state';
$pvePubKey = getenv('PVE_PUBKEY') ?: '';

if ($action === 'version') {
    $cacheFile = __DIR__ . '/../data/version.json';
    $cacheTTL = 3600;
    
    if (file_exists($cacheFile) && (time() - filemtime($cacheFile)) < $cacheTTL) {
        $cached = json_decode(file_get_contents($cacheFile), true);
        if ($cached) {
            send_json($cached);
        }
    }
    
    $currentVersion = 'Local';
    $currentCommit = 'unknown';
    $availableVersion = 'unknown';
    $availableCommit = 'unknown';
    $updateAvailable = false;
    
    $gitHeadFile = __DIR__ . '/../.git/HEAD';
    if (file_exists($gitHeadFile)) {
        $head = trim(file_get_contents($gitHeadFile));
        if (strpos($head, 'ref: refs/heads/') === 0) {
            $refPath = __DIR__ . '/../.git/' . substr($head, 5);
            if (file_exists($refPath)) {
                $currentCommit = trim(file_get_contents($refPath));
                $currentVersion = substr($currentCommit, 0, 7);
            }
        } else {
            $currentCommit = $head;
            $currentVersion = substr($currentCommit, 0, 7);
        }
    }
    
    $context = stream_context_create([
        'http' => [
            'header' => "User-Agent: usbip-panel\r\n",
            'timeout' => 3,
        ],
    ]);
    
    $response = @file_get_contents(
        'https://api.github.com/repos/smv7/usbip-panel/releases/latest',
        false,
        $context
    );
    
    if ($response !== false) {
        $data = json_decode($response, true);
        if (isset($data['tag_name'])) {
            $availableVersion = ltrim($data['tag_name'], 'v');
            $availableCommit = substr($data['target_commitish'] ?? 'unknown', 0, 7);
            if ($currentCommit !== 'unknown' && $availableCommit !== 'unknown') {
                $updateAvailable = ($currentCommit !== $availableCommit);
            }
        }
    }
    
    if ($currentVersion === 'Local' && $availableVersion !== 'unknown') {
        $currentVersion = $availableVersion;
    }
    
    $result = [
        'current_version'   => $currentVersion,
        'current_commit'    => $currentCommit,
        'available_version' => $availableVersion,
        'available_commit'  => $availableCommit,
        'update_available'  => $updateAvailable,
    ];
    
    file_put_contents($cacheFile, json_encode($result));
    send_json($result);
}

if ($action === 'setup-pve') {
    $tplPath = $scriptsDir . '/setup-pve.sh';
    if (!is_file($tplPath)) {
        send_json(['error' => 'Setup script not found'], 404);
    }
    
    $pubKey = trim((string)($_GET['pubkey'] ?? $pvePubKey));
    $pubKey = preg_replace('/[\r\n]+/', '', $pubKey) ?? '';
    $pubKey = trim($pubKey, "\"'");
    
    if ($pubKey !== '' && !preg_match('/^(?:ssh-(?:ed25519|rsa|dss)|ecdsa-sha2-nistp(?:256|384|521)|sk-(?:ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)\s+[A-Za-z0-9+\/]+=*(?:\s+\S+)?$/', $pubKey)) {
        send_json(['error' => 'Invalid SSH public key format'], 400);
    }
    
    $tpl = file_get_contents($tplPath) ?: '';
    $tpl = str_replace(['__PVE_USER__', '__PUBKEY__'], [$pveUser, $pubKey], $tpl);
    
    header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
    header('Content-Type: text/plain; charset=utf-8');
    echo $tpl;
    exit;
}

if ($action === 'update-pve') {
    $privKey = $secretsDir . '/id_ed25519';
    $pubKey = $secretsDir . '/id_ed25519.pub';
    $hostsFile = $secretsDir . '/known_hosts';
    $setupScript = $scriptsDir . '/setup-pve.sh';
    
    if (!is_file($privKey)) {
        send_json(['error' => 'SSH private key not found at: ' . $privKey], 500);
    }
    if (!is_file($pubKey)) {
        send_json(['error' => 'SSH public key not found at: ' . $pubKey], 500);
    }
    if (!is_file($setupScript)) {
        send_json(['error' => 'setup-pve.sh not found'], 404);
    }
    
    $pubkeyContent = trim(file_get_contents($pubKey));
    $scriptContent = file_get_contents($setupScript);
    $scriptContent = str_replace(['__PVE_USER__', '__PUBKEY__'], [$pveUser, $pubkeyContent], $scriptContent);
    
    $cmd = sprintf(
        'ssh -i %s -o UserKnownHostsFile=%s -o StrictHostKeyChecking=no -o ConnectTimeout=10 %s@%s setup',
        escapeshellarg($privKey),
        escapeshellarg($hostsFile),
        escapeshellarg($pveSshUser),
        escapeshellarg($pveHost)
    );
    
    $descriptorspec = [
        0 => ['pipe', 'r'],
        1 => ['pipe', 'w'],
        2 => ['pipe', 'w'],
    ];
    
    $process = proc_open($cmd, $descriptorspec, $pipes);
    
    if (!is_resource($process)) {
        send_json(['error' => 'Failed to start SSH process'], 500);
    }
    
    fwrite($pipes[0], $scriptContent);
    fclose($pipes[0]);
    
    $stdout = stream_get_contents($pipes[1]);
    $stderr = stream_get_contents($pipes[2]);
    fclose($pipes[1]);
    fclose($pipes[2]);
    
    $exitCode = proc_close($process);
    
    send_json([
        'success' => $exitCode === 0,
        'output' => trim($stdout . "\n" . $stderr),
    ]);
}

if ($action === 'download') {
    $file = $_GET['file'] ?? '';
    $allowed = ['client-sync.ps1', 'usbip-ctl.sh', 'setup-pve.sh'];
    
    if (!in_array($file, $allowed, true)) {
        http_response_code(404);
        exit;
    }
    
    $path = __DIR__ . '/../scripts/' . $file;
    if (!is_file($path)) {
        http_response_code(404);
        exit;
    }
    
    $content = file_get_contents($path);
    $etag = '"' . md5($content) . '"';
    
    header('Cache-Control: no-cache');
    header('ETag: ' . $etag);
    header('Last-Modified: ' . gmdate('D, d M Y H:i:s', filemtime($path)) . ' GMT');
    
    if (isset($_SERVER['HTTP_IF_NONE_MATCH']) && $_SERVER['HTTP_IF_NONE_MATCH'] === $etag) {
        http_response_code(304);
        exit;
    }
    
    header('Content-Type: application/octet-stream');
    header('Content-Disposition: attachment; filename="' . $file . '"');
    echo $content;
    exit;
}

if ($action === 'install-client') {
    $tplPath = $scriptsDir . '/install-client.ps1';
    if (!is_file($tplPath)) {
        send_json(['error' => 'Installer not found'], 404);
    }
    
    $scheme = (!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off') ? 'https' : 'http';
    $host = $_SERVER['HTTP_HOST'] ?? 'localhost';
    $url = $scheme . '://' . $host;
    $tpl = file_get_contents($tplPath) ?: '';
    $tpl = str_replace(
        ['__SERVER_URL__', '__CLIENT_TOKEN__', '__USBIP_HOST__'],
        [$url, $clientToken, $pveHost],
        $tpl
    );
    
    header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
    header('Content-Type: text/plain; charset=utf-8');
    echo $tpl;
    exit;
}

if ($action === 'state') {
    $state = null;
    if (is_file($statePath)) {
        $decoded = json_decode((string)@file_get_contents($statePath), true);
        if (!is_array($decoded)) {
            send_json(['error' => 'state.json is unreadable or corrupt'], 500);
        }
        $state = $decoded;
    }
    
    if ($state === null) {
        if (!is_dir($dataDir) || !is_writable($dataDir)) {
            send_json(['error' => 'State storage unavailable: data dir is not writable'], 500);
        }
        $state = default_state();
    }
    
    if (($_GET['client'] ?? '') === '1' && check_client_auth($clientToken)) {
        $state['client']['last_seen_at'] = time();
        $state['client']['status'] = empty($state['client']['last_error']) ? 'ok' : 'error';
        try {
            write_json_atomic($statePath, $state);
        } catch (RuntimeException $e) {
            send_json(['error' => 'Failed to persist state: ' . $e->getMessage()], 500);
        }
    }
    
    send_json(with_resync($state, $resyncPath));
}

if ($action === 'client-ack' && $_SERVER['REQUEST_METHOD'] === 'POST') {
    if (!check_client_auth($clientToken)) {
        send_json(['error' => 'Unauthorized client'], 401);
    }
    
    $body = json_decode(file_get_contents('php://input') ?: '{}', true) ?: [];
    $state = read_json($statePath, default_state());
    
    if (!isset($state['labels'])) { $state['labels'] = []; }
    if (!isset($state['unmatched_labels'])) { $state['unmatched_labels'] = []; }
    
    $discLabels = $body['discovered_labels'] ?? null;
    $forceLabels = !empty($body['force_labels']) && is_bool($body['force_labels']) ? $body['force_labels'] : false;
    $labelStats = ['matched' => 0, 'unmatched' => 0];
    
    if (is_array($discLabels)) {
        $reg = read_json($registryPath, default_registry());
        $tokenIds = [];
        foreach (array_merge(
            is_array($state['tokens'] ?? null) ? $state['tokens'] : [],
            is_array($reg['tokens'] ?? null) ? $reg['tokens'] : []
        ) as $tid => $tmeta) {
            $tid = (string)$tid;
            if ($tid === '') {
                continue;
            }
            $tokenIds[strtolower($tid)] = $tid;
        }
        
        $serialMap = [];
        foreach ($tokenIds as $tid) {
            $parts = explode(':', $tid);
            $serial = strtolower((string)end($parts));
            if ($serial !== '') {
                $serialMap[$serial] = $tid;
            }
            $vidpid = strtolower(implode(':', array_slice($parts, 0, 2)));
            if ($vidpid !== '') {
                $serialMap[$vidpid] = $tid;
            }
        }
        
        $unmatchedKeys = [];
        foreach ($discLabels as $key => $label) {
            $key = trim((string)$key);
            $label = (string)($label ?? '');
            if (mb_strlen($label) > 120) {
                $label = mb_substr($label, 0, 120);
            }
            $lower = strtolower($key);
            $target = null;
            
            if (isset($tokenIds[$lower])) {
                $target = $tokenIds[$lower];
            } elseif (isset($serialMap[$lower])) {
                $target = $serialMap[$lower];
            } elseif (isset($state['labels'][$key])) {
                $target = $key;
            }
            
            if ($target === null) {
                $cn = strtolower(trim(explode('(', $label)[0]));
                if ($cn !== '' && isset($serialMap[$cn])) {
                    $target = $serialMap[$cn];
                }
            }
            
            if ($target === null) {
                $unmatchedKeys[] = $key;
                continue;
            }
            
            $existing = $state['labels'][$target] ?? null;
            if (is_array($existing) && ($existing['source'] ?? '') === 'manual' && !empty($existing['label']) && !$forceLabels) {
                continue;
            }
            
            $state['labels'][$target] = ['label' => $label, 'source' => 'agent'];
            $labelStats['matched']++;
        }
        
        $labelStats['unmatched'] = count($unmatchedKeys);
        $state['unmatched_labels'] = array_values(array_unique($unmatchedKeys));
        
        if ($labelStats['matched'] === 0 && count($discLabels) > 0) {
            $keys = array_map('strval', array_keys($discLabels));
            sort($keys);
            $dedupKey = implode(',', $keys);
            $dedupPath = $dataDir . '/client_ack_dedup.json';
            $now = time();
            $dedupMap = read_json($dedupPath, []);
            
            if (($now - (int)($dedupMap[$dedupKey] ?? 0)) >= 60) {
                $dedupMap[$dedupKey] = $now;
                $pruned = [];
                foreach ($dedupMap as $k => $v) {
                    if (($now - (int)$v) < 60) {
                        $pruned[$k] = $v;
                    }
                }
                if (is_writable($dataDir)) {
                    write_json_atomic($dedupPath, $pruned);
                }
                error_log('usbip-panel: discovered_labels had no token match (keys=' . $dedupKey . '); labels stay empty');
            }
        }
    }
    
    $unmatched = $body['unmatched_labels'] ?? null;
    if (is_array($unmatched)) {
        $base = is_array($state['unmatched_labels'] ?? null) ? $state['unmatched_labels'] : [];
        $state['unmatched_labels'] = array_values(array_unique(array_merge($base, array_map('trim', $unmatched))));
    }
    
    $state['client']['last_seen_at'] = time();
    $state['client']['last_sync_at'] = time();
    
    if (isset($body['resync_ack'])) {
        $state['client']['resync_ack'] = (int)$body['resync_ack'];
    }
    
    $state['client']['last_ack_generation'] = (int)($body['generation'] ?? 0);
    $state['client']['attached_count'] = (int)($body['attached_count'] ?? 0);
    $state['client']['last_error'] = $body['error'] ?? null;
    $state['client']['status'] = empty($body['error']) ? 'ok' : 'error';
    
    try {
        write_json_atomic($statePath, $state);
    } catch (RuntimeException $e) {
        send_json(['error' => 'Failed to persist state: ' . $e->getMessage()], 500);
    }
    
    send_json(['ok' => true, 'discovered_labels' => $labelStats]);
}

if ($action === 'snapshot') {
    [$code, $out, $err] = run_ssh('snapshot', $pveHost, $pveSshUser, $sshKey, $knownHosts);
    $state = read_json($statePath, default_state());
    $reg = read_json($registryPath, default_registry());
    
    $stateTokens = is_array($state['tokens'] ?? null) ? $state['tokens'] : [];
    $regTokens = is_array($reg['tokens'] ?? null) ? $reg['tokens'] : [];
    $tokens = array_replace($stateTokens, $regTokens);
    
    $state['server']['last_attempt_at'] = time();
    $devices = [];
    $boundBusids = [];
    
    if ($code === 0) {
        [$devices, $boundBusids] = parse_snapshot($out);
        $state['server']['status'] = 'ok';
        $state['server']['last_ok_at'] = time();
        $state['server']['last_error'] = null;
        $state['server']['match_count'] = count($boundBusids);
    } else {
        $state['server']['status'] = 'error';
        $state['server']['last_error'] = $err ?: "SSH exit code $code";
    }
    
    $persistError = null;
    try {
        write_json_atomic($statePath, $state);
    } catch (RuntimeException $e) {
        $persistError = $e->getMessage();
    }
    
    $allIds = array_unique(array_merge(array_keys($tokens), array_keys($devices)));
    $rows = [];
    $labelsMap = is_array($state['labels'] ?? null) ? $state['labels'] : [];
    
    foreach ($allIds as $id) {
        $meta = $tokens[$id] ?? ['label' => '', 'profile' => 'cold'];
        $live = $devices[$id] ?? null;
        $lbl = $labelsMap[$id] ?? null;
        
        $label = '';
        $source = null;
        
        if (is_array($lbl) && ($lbl['source'] ?? '') === 'manual') {
            $label = (string)($lbl['label'] ?? '');
            $source = 'manual';
        } elseif (is_array($lbl) && ($lbl['source'] ?? '') === 'agent') {
            $label = (string)($lbl['label'] ?? '');
            $source = 'agent';
        } elseif (($meta['label'] ?? '') !== '') {
            $label = (string)($meta['label'] ?? '');
            $source = 'manual';
        }
        
        $rows[] = [
            'id'           => $id,
            'vid_pid'      => $live['vid_pid'] ?? explode(':', $id)[0] . ':' . (explode(':', $id)[1] ?? '0000'),
            'serial'       => $live['serial'] ?? (explode(':', $id)[2] ?? $id),
            'busid'        => $live['busid'] ?? null,
            'online'       => $live !== null,
            'label'        => $label,
            'profile'      => (string)($meta['profile'] ?? 'cold'),
            'label_source' => $source,
        ];
    }
    
    $payload = [
        'profiles'         => $reg['profiles'] ?? ['daily', 'reports', 'cold'],
        'tokens'           => $rows,
        'bound_busids'     => $boundBusids,
        'state'            => with_resync($state, $resyncPath),
        'unmatched_labels' => is_array($state['unmatched_labels'] ?? null) ? $state['unmatched_labels'] : [],
    ];
    
    if ($persistError !== null) {
        $payload['persist_error'] = $persistError;
    }
    
    send_json($payload);
}

if ($action === 'save' && $_SERVER['REQUEST_METHOD'] === 'POST') {
    $body = json_decode(file_get_contents('php://input') ?: '{}', true) ?: [];
    $incoming = $body['tokens'] ?? [];
    
    if (!is_array($incoming)) {
        send_json(['error' => 'Invalid tokens payload'], 400);
    }
    
    $reg = read_json($registryPath, default_registry());
    $map = [];
    
    foreach ($incoming as $t) {
        $id = (string)($t['id'] ?? '');
        if ($id === '') {
            continue;
        }
        $map[$id] = [
            'label'   => trim((string)($t['label'] ?? '')),
            'profile' => (string)($t['profile'] ?? 'cold'),
        ];
    }
    
    $state = read_json($statePath, default_state());
    
    if (!isset($state['labels'])) { $state['labels'] = []; }
    if (!isset($state['tokens'])) { $state['tokens'] = []; }
    
    foreach ($incoming as $t) {
        $id = (string)($t['id'] ?? '');
        if ($id === '') {
            continue;
        }
        $label = trim((string)($t['label'] ?? ''));
        $existing = $state['labels'][$id] ?? null;
        $wasAgent = is_array($existing) && ($existing['source'] ?? '') === 'agent' && ($existing['label'] ?? '') !== '';
        
        if ($label === '' && $wasAgent) {
            $map[$id]['label'] = (string)$existing['label'];
            continue;
        }
        
        if ($label !== '') {
            $state['labels'][$id] = ['label' => $label, 'source' => 'manual'];
        }
    }
    
    $reg['tokens'] = $map;
    $state['tokens'] = $map;
    
    try {
        write_json_atomic($registryPath, $reg);
    } catch (RuntimeException $e) {
        send_json(['error' => 'Failed to save registry: ' . $e->getMessage()], 500);
    }
    
    try {
        write_json_atomic($statePath, $state);
    } catch (RuntimeException $e) {
        send_json(['error' => 'Failed to persist state: ' . $e->getMessage()], 500);
    }
    
    send_json(['ok' => true]);
}

if ($action === 'apply' && $_SERVER['REQUEST_METHOD'] === 'POST') {
    $fp = fopen($lockPath, 'c+');
    if (!$fp || !flock($fp, LOCK_EX | LOCK_NB)) {
        send_json(['error' => 'Выполнение уже выполняется другим пользователем (usb.lock)'], 409);
    }
    
    try {
        $body = json_decode(file_get_contents('php://input') ?: '{}', true) ?: [];
        $profile = (string)($body['profile'] ?? '');
        $reg = read_json($registryPath, default_registry());
        $regTokens = is_array($reg['tokens'] ?? null) ? $reg['tokens'] : [];
        $state = read_json($statePath, default_state());
        
        if (!isset($state['tokens'])) { $state['tokens'] = []; }
        if (!isset($state['labels'])) { $state['labels'] = []; }
        
        $bodyTokens = $body['tokens'] ?? null;
        if ($bodyTokens !== null && is_array($bodyTokens)) {
            $tokens = $regTokens;
            foreach ($bodyTokens as $t) {
                $id = (string)($t['id'] ?? '');
                if ($id === '') {
                    continue;
                }
                $label = trim((string)($t['label'] ?? ''));
                $profileV = (string)($t['profile'] ?? 'cold');
                $tokens[$id] = ['label' => $label, 'profile' => $profileV];
                $existing = $state['labels'][$id] ?? null;
                $wasAgent = is_array($existing) && ($existing['source'] ?? '') === 'agent' && ($existing['label'] ?? '') !== '';
                
                if ($label === '' && $wasAgent) {
                    $tokens[$id]['label'] = (string)$existing['label'];
                    continue;
                }
                
                if ($label !== '') {
                    $state['labels'][$id] = ['label' => $label, 'source' => 'manual'];
                }
            }
            $state['tokens'] = $tokens;
            $reg['tokens'] = $tokens;
            
            try {
                write_json_atomic($registryPath, $reg);
                write_json_atomic($statePath, $state);
            } catch (RuntimeException $e) {
                send_json(['error' => 'Failed to persist tokens: ' . $e->getMessage()], 500);
            }
        } else {
            $tokens = $regTokens;
        }
        
        $state['server']['last_attempt_at'] = time();
        [$code, $out, $err] = run_ssh('snapshot', $pveHost, $pveSshUser, $sshKey, $knownHosts);
        
        if ($code !== 0) {
            $state['server']['status'] = 'error';
            $state['server']['last_error'] = $err ?: "SSH snapshot failed ($code)";
            write_json_atomic($statePath, $state);
            send_json(['error' => $state['server']['last_error']], 502);
        }
        
        [$devices] = parse_snapshot($out);
        $busIds = [];
        $seen = [];
        $applyError = null;
        
        foreach ($tokens as $id => $meta) {
            if (($meta['profile'] ?? '') !== $profile) {
                continue;
            }
            $live = $devices[$id] ?? null;
            if ($live === null || !isset($live['busid'])) {
                continue;
            }
            $busid = (string)$live['busid'];
            if ($busid === '') {
                continue;
            }
            if (!preg_match('/^[0-9]+-[0-9]+(\.[0-9]+)*$/', $busid)) {
                $applyError = 'Invalid busid: ' . $busid;
                break;
            }
            if (!isset($seen[$busid])) {
                $seen[$busid] = true;
                $busIds[] = $busid;
            }
        }
        
        if ($applyError === null && count($busIds) === 0) {
            $applyError = 'Нет устройств в профиле «' . $profile . '» с доступным busid (список пуст)';
        }
        
        if ($applyError === null && count($busIds) > 16) {
            $applyError = 'Превышен лимит для usbip_host: 16 слотов (' . count($busIds) . ')';
        }
        
        if ($applyError !== null) {
            $state['server']['status'] = 'error';
            $state['server']['last_error'] = $applyError;
            try {
                write_json_atomic($statePath, $state);
            } catch (RuntimeException $e) {}
            send_json(['error' => $applyError], 400);
        }
        
        $applyCmd = 'apply' . (count($busIds) ? ' ' . implode(' ', $busIds) : '');
        [$code2, $out2, $err2] = run_ssh($applyCmd, $pveHost, $pveSshUser, $sshKey, $knownHosts);
        
        if ($code2 !== 0) {
            $state['server']['status'] = 'error';
            $state['server']['last_error'] = $err2 ?: "SSH apply failed ($code2)";
            write_json_atomic($statePath, $state);
            send_json(['error' => $state['server']['last_error']], 502);
        }
        
        $state['generation'] = (int)$state['generation'] + 1;
        $state['applied_profile'] = $profile;
        $state['server']['status'] = 'ok';
        
        $prevMatch = (int)($state['server']['match_count'] ?? 0);
        $newMatch = count($busIds);
        $boundCount = max(0, $newMatch - $prevMatch);
        $unboundCount = max(0, $prevMatch - $newMatch);
        $keptCount = min($prevMatch, $newMatch);
        
        $state['server']['last_ok_at'] = time();
        $state['server']['last_error'] = null;
        $state['server']['match_count'] = $newMatch;
        
        write_json_atomic($statePath, $state);
        
        if (is_file($resyncPath)) {
            unlink($resyncPath);
        }
        
        send_json(['ok' => true, 'bound_count' => $newMatch, 'bound' => $boundCount, 'unbound' => $unboundCount, 'kept' => $keptCount, 'state' => $state]);
    } catch (Throwable $e) {
        send_json(['error' => 'Apply failed: ' . $e->getMessage()], 500);
    } finally {
        flock($fp, LOCK_UN);
        fclose($fp);
    }
}

if ($action === 'unbind' && $_SERVER['REQUEST_METHOD'] === 'POST') {
    $body = json_decode(file_get_contents('php://input') ?: '{}', true) ?: [];
    $busid = trim((string)($body['busid'] ?? ''), " \t\n\r\0\x0B'\"");
    
    if ($busid === '' || !preg_match('/^[0-9]+-[0-9]+(\.[0-9]+)*$/', $busid)) {
        send_json(['error' => 'Invalid busid: ' . $busid], 400);
    }
    
    $fp = fopen($lockPath, 'c+');
    if (!$fp || !flock($fp, LOCK_EX | LOCK_NB)) {
        send_json(['error' => 'Выполнение уже выполняется другим пользователем (usb.lock)'], 409);
    }
    
    $applyCmd = 'usbip unbind -b ' . escapeshellarg($busid);
    [$code, $out, $err] = run_ssh($applyCmd, $pveHost, $pveSshUser, $sshKey, $knownHosts);
    
    if ($code !== 0) {
        send_json(['unbind_ok' => false, 'error' => $err ?: "SSH unbind failed ($code)"], 502);
    }
    
    try {
        $seq = $requestResync();
    } catch (RuntimeException $e) {
        $seq = null;
    }
    
    send_json(['unbind_ok' => true, 'busid' => $busid, 'resync_seq' => $seq]);
}

if ($action === 'resync' && $_SERVER['REQUEST_METHOD'] === 'POST') {
    $fp = fopen($lockPath, 'c+');
    if (!$fp || !flock($fp, LOCK_EX | LOCK_NB)) {
        send_json(['error' => 'Выполнение уже выполняется другим пользователем (usb.lock)'], 409);
    }
    
    try {
        $seq = $requestResync();
    } catch (RuntimeException $e) {
        send_json(['error' => 'Failed to persist resync: ' . $e->getMessage()], 500);
    }
    
    if ($seq === null) {
        send_json(['error' => 'SSH snapshot failed'], 502);
    }
    
    send_json(['ok' => true, 'resync_seq' => $seq]);
}

send_json(['error' => 'Unknown action'], 404);
