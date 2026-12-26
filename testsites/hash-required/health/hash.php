<?php
header('Content-Type: text/plain; charset=UTF-8');
$hash = $_GET['hash'] ?? '';
if ($hash === '') {
    http_response_code(403);
    echo "NO\n";
    exit;
}
$bin = '/usr/local/bin/argusttl';
$cmd = $bin . ' --hash ' . escapeshellarg($hash);
exec($cmd . ' 2>/dev/null', $output, $rc);
if ($rc === 0) {
    echo "OK\n";
    exit;
}
http_response_code(403);
echo "NO\n";
