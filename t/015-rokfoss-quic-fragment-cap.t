use strict;
use warnings;

use Digest::SHA qw(hmac_sha256);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use IO::Select;
use IO::Socket::INET;
use IPC::Run3 qw(run3);
use POSIX qw(WNOHANG);
use Test::More;

my $nginx = $ENV{TEST_NGINX_BINARY};
if (!defined $nginx || $nginx eq '') {
    my $prefix = $ENV{OPENRESTY_PREFIX} || '/usr/local/openresty';
    $nginx = File::Spec->catfile($prefix, 'nginx', 'sbin', 'nginx');
    $nginx = File::Spec->catfile($prefix, 'bin', 'openresty') unless -x $nginx;
}
plan skip_all => 'OpenResty binary is not available' unless -x $nginx;

my ($vout, $verr) = ('', '');
my $nothing = '';
run3([$nginx, '-V'], undef, \$vout, \$verr);
my $flags = $vout . $verr;
plan skip_all => 'nginx built without --with-http_ssl_module'
    unless $flags =~ /--with-http_ssl_module/;
plan skip_all => 'nginx built without --with-http_v3_module'
    unless $flags =~ /--with-http_v3_module/;

# Regression guard for the rokfoss_quic_fragment_cap patch.
#
# ngx_quic_write_buffer() allocates one chain link for every received
# fragment, and a hole at the start of the buffer stops
# ngx_quic_read_buffer() from consuming anything.  A peer therefore turns
# one byte per CRYPTO frame into one chain link of ~98 bytes, and a frame
# at an offset below the end of the buffer makes the buffer walk the chain
# from the head (O(n) per frame).
#
# The patch caps the links: 1024 for the CRYPTO reassembly buffer of every
# packet number space (NGX_QUIC_CRYPTO_RECV_CHAIN_MAX) and, per stream, the
# stream receive window / 64 clamped to [1024, 16384].  Exceeding the CRYPTO
# cap closes the connection with CRYPTO_BUFFER_EXCEEDED (0x0d).
#
# This file replays that with hand-crafted QUIC v1 Initial packets.  The
# Initial keys are derived from the client's first Destination Connection
# ID (RFC 9001 section 5.2), so no TLS stack and no external QUIC client
# is needed: the fragments are simply CRYPTO frames at offsets 1..N, which
# leave offset 0 as a hole so nothing is handed to OpenSSL.

# ---------------------------------------------------------------- AES-128
# FIPS-197, plus GCM (SP 800-38D) and HKDF-SHA256 (RFC 8446 labels), so the
# test can build a valid Initial packet with core Perl only.  The vectors
# asserted below pin the implementation.

my @SBOX;

sub gf_mul8 {
    my ($a, $b) = @_;
    my $p = 0;
    for (1 .. 8) {
        $p ^= $a if $b & 1;
        my $hi = $a & 0x80;
        $a = ($a << 1) & 0xff;
        $a ^= 0x1b if $hi;
        $b >>= 1;
    }
    return $p;
}

sub gf_inv8 {
    my ($a) = @_;
    return 0 if $a == 0;
    my ($r, $base, $e) = (1, $a, 254);
    while ($e) {
        $r = gf_mul8($r, $base) if $e & 1;
        $base = gf_mul8($base, $base);
        $e >>= 1;
    }
    return $r;
}

for my $i (0 .. 255) {
    my $b = gf_inv8($i);
    my $s = $b;
    my $r = $b;
    for (1 .. 4) { $r = (($r << 1) | ($r >> 7)) & 0xff; $s ^= $r; }
    $SBOX[$i] = $s ^ 0x63;
}

sub aes128_expand_key {
    my ($key) = @_;
    my @w;
    for my $i (0 .. 3) {
        $w[$i] = [ unpack('C4', substr($key, 4 * $i, 4)) ];
    }
    my $rcon = 1;
    for my $i (4 .. 43) {
        my @t = @{ $w[ $i - 1 ] };
        if ($i % 4 == 0) {
            @t = ( $t[1], $t[2], $t[3], $t[0] );
            @t = map { $SBOX[$_] } @t;
            $t[0] ^= $rcon;
            $rcon = gf_mul8($rcon, 2);
        }
        $w[$i] = [ map { $w[ $i - 4 ][$_] ^ $t[$_] } 0 .. 3 ];
    }
    my @rk;
    for my $r (0 .. 10) {
        $rk[$r] = pack('C*', map { @{ $w[ 4 * $r + $_ ] } } 0 .. 3);
    }
    return \@rk;
}

sub aes128_encrypt_block {
    my ($rk, $in) = @_;
    my @s = unpack('C*', $in);
    my @k = unpack('C*', $rk->[0]);
    $s[$_] ^= $k[$_] for 0 .. 15;

    for my $r (1 .. 10) {
        $s[$_] = $SBOX[ $s[$_] ] for 0 .. 15;

        my @t;
        for my $c (0 .. 3) {
            for my $row (0 .. 3) {
                $t[ 4 * $c + $row ] = $s[ 4 * ( ( $c + $row ) % 4 ) + $row ];
            }
        }
        @s = @t;

        if ($r != 10) {
            for my $c (0 .. 3) {
                my ($a0, $a1, $a2, $a3) = @s[ 4 * $c .. 4 * $c + 3 ];
                $s[ 4 * $c + 0 ] = gf_mul8(2, $a0) ^ gf_mul8(3, $a1) ^ $a2 ^ $a3;
                $s[ 4 * $c + 1 ] = $a0 ^ gf_mul8(2, $a1) ^ gf_mul8(3, $a2) ^ $a3;
                $s[ 4 * $c + 2 ] = $a0 ^ $a1 ^ gf_mul8(2, $a2) ^ gf_mul8(3, $a3);
                $s[ 4 * $c + 3 ] = gf_mul8(3, $a0) ^ $a1 ^ $a2 ^ gf_mul8(2, $a3);
            }
        }

        @k = unpack('C*', $rk->[$r]);
        $s[$_] ^= $k[$_] for 0 .. 15;
    }
    return pack('C*', @s);
}

# ---------------------------------------------------------------- GCM

sub ghash_mul {
    my ($x, $v) = @_;
    my $z = "\0" x 16;
    for my $i (0 .. 127) {
        my $bit = ( ord( substr( $x, $i >> 3, 1 ) ) >> ( 7 - ( $i & 7 ) ) ) & 1;
        $z ^= $v if $bit;
        my $lsb = ord( substr( $v, 15, 1 ) ) & 1;
        my @b = unpack('C*', $v);
        my @o;
        for my $j (0 .. 15) {
            my $hi = $j > 0 ? ( $b[ $j - 1 ] & 1 ) : 0;
            $o[$j] = ( $b[$j] >> 1 ) | ( $hi << 7 );
        }
        $v = pack('C*', @o);
        substr($v, 0, 1) = chr( ord( substr( $v, 0, 1 ) ) ^ 0xe1 ) if $lsb;
    }
    return $z;
}

sub inc32 {
    my ($ctr) = @_;
    my $n = unpack('N', substr($ctr, 12, 4));
    return substr($ctr, 0, 12) . pack('N', ($n + 1) & 0xffffffff);
}

sub gcm_encrypt {
    my ($rk, $iv, $plaintext, $aad) = @_;
    my $h = aes128_encrypt_block($rk, "\0" x 16);
    my $j0 = $iv . "\x00\x00\x00\x01";
    my $ctr = inc32($j0);
    my $ct = '';
    for (my $o = 0; $o < length($plaintext); $o += 16) {
        my $blk = substr($plaintext, $o, 16);
        my $ks = aes128_encrypt_block($rk, $ctr);
        $ct .= $blk ^ substr($ks, 0, length($blk));
        $ctr = inc32($ctr);
    }

    my $y = "\0" x 16;
    for my $data ($aad, $ct) {
        my $d = $data;
        $d .= "\0" x ((16 - length($d) % 16) % 16);
        for (my $o = 0; $o < length($d); $o += 16) {
            $y = ghash_mul($y ^ substr($d, $o, 16), $h);
        }
    }
    my $lens = "\0\0\0\0" . pack('N', length($aad) * 8)
             . "\0\0\0\0" . pack('N', length($ct) * 8);
    my $s = ghash_mul($y ^ $lens, $h);
    return $ct . (aes128_encrypt_block($rk, $j0) ^ $s);
}

# ---------------------------------------------------------------- HKDF

sub hkdf_extract { my ($salt, $ikm) = @_; return hmac_sha256($ikm, $salt); }

sub hkdf_expand {
    my ($secret, $info, $len) = @_;
    my $out = '';
    my $t = '';
    for (my $i = 1; length($out) < $len; $i++) {
        $t = hmac_sha256($t . $info . chr($i), $secret);
        $out .= $t;
    }
    return substr($out, 0, $len);
}

sub expand_label {
    my ($secret, $label, $ctx, $len) = @_;
    my $full = 'tls13 ' . $label;
    my $info = pack('n', $len) . chr(length($full)) . $full . chr(length($ctx)) . $ctx;
    return hkdf_expand($secret, $info, $len);
}

# RFC 9001 section 5.2: Initial keys come from the client's original DCID.
sub quic_initial_keys {
    my ($dcid) = @_;
    my $salt = pack('H*', '38762cf7f55934b34d179ae6a4c80cadccbb7f0a');
    my $initial = hkdf_extract($salt, $dcid);
    my $client = expand_label($initial, 'client in', '', 32);
    return {
        key => expand_label($client, 'quic key', '', 16),
        iv  => expand_label($client, 'quic iv', '', 12),
        hp  => expand_label($client, 'quic hp', '', 16),
    };
}

# ---------------------------------------------------------------- QUIC

sub quic_varint {
    my ($v) = @_;
    return chr($v) if $v < 64;
    return pack('n', 0x4000 | $v) if $v < 16384;
    return pack('N', 0x80000000 | $v) if $v < (1 << 30);
    die "varint too large: $v";
}

sub build_initial {
    my ($dcid, $scid, $pn, $payload, $keys, $rk, $hprk) = @_;

    my $pn_len = 1;
    my $fixed = 1 + 4 + 1 + length($dcid) + 1 + length($scid) + 1;
    my $plen = 1200 - ($fixed + 2 + $pn_len + 16);   # length varint is 2 bytes
    die "payload overflow" if length($payload) > $plen;
    $payload .= "\0" x ($plen - length($payload));

    my $hdr = chr(0xc0 | ($pn_len - 1)) . pack('N', 1)
            . chr(length($dcid)) . $dcid
            . chr(length($scid)) . $scid
            . chr(0)                                  # token length 0
            . quic_varint($pn_len + length($payload) + 16);
    my $pn_off = length($hdr);
    my $aad = $hdr . substr(pack('N', $pn), -$pn_len);

    my $nonce = $keys->{iv} ^ ("\0" x 11) . chr($pn);
    my $pkt = $aad . gcm_encrypt($rk, $nonce, $payload, $aad);

    my $mask = aes128_encrypt_block($hprk, substr($pkt, $pn_off + 4, 16));
    substr($pkt, 0, 1) = chr(ord(substr($pkt, 0, 1)) ^ (ord(substr($mask, 0, 1)) & 0x0f));
    substr($pkt, $pn_off, 1) = chr(ord(substr($pkt, $pn_off, 1)) ^ ord(substr($mask, 1, 1)));
    return $pkt;
}

sub parse_server_scid {
    my ($buf) = @_;
    return undef if !defined($buf) || length($buf) < 7;
    return undef unless ord(substr($buf, 0, 1)) & 0x80;    # long header
    my $i = 5;
    $i += 1 + ord(substr($buf, $i, 1));                    # dcid
    return undef if $i >= length($buf);
    my $slen = ord(substr($buf, $i, 1));
    return substr($buf, $i + 1, $slen);
}

sub free_udp_port {
    my $s = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'udp', ReuseAddr => 1,
    ) or die "cannot allocate a free udp port: $!";
    my $p = $s->sockport;
    close $s;
    return $p;
}

# Open a new connection and send $nfrags one-byte CRYPTO fragments at
# offsets 1..$nfrags (offset 0 stays a hole).  Returns true if nginx
# answered the first packet, i.e. the connection was accepted.
sub send_fragments {
    my ($port, $nfrags) = @_;
    my $dcid = join '', map { chr(int(rand 256)) } 1 .. 8;
    my $scid = join '', map { chr(int(rand 256)) } 1 .. 8;

    my $sock = IO::Socket::INET->new(
        PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'udp',
    ) or die "udp socket: $!";
    my $sel = IO::Select->new($sock);

    my $keys = quic_initial_keys($dcid);
    my $rk = aes128_expand_key($keys->{key});
    my $hprk = aes128_expand_key($keys->{hp});

    my $cur_dcid = $dcid;
    my $pn = 0;
    my $off = 1;
    my $replied = 0;

    my $send_batch = sub {
        my $fixed = 1 + 4 + 1 + length($cur_dcid) + 1 + length($scid) + 1;
        my $cap = 1200 - ($fixed + 2 + 1 + 16);
        my $payload = '';
        while ($off <= $nfrags) {
            my $f = chr(0x06) . quic_varint($off) . chr(1)
                  . chr(0x41 + ($off % 26));
            last if length($payload) + length($f) > $cap;
            $payload .= $f;
            $off++;
        }
        return 0 unless length $payload;

        $sock->send(build_initial($cur_dcid, $scid, $pn, $payload,
                                  $keys, $rk, $hprk));
        $pn++;
        return 1;
    };

    return 0 unless $send_batch->();

    # The first reply carries the server's SCID, which the next packets
    # must use as Destination Connection ID.
    for (1 .. 100) {
        next unless $sel->can_read(0.05);
        my $buf;
        $sock->recv($buf, 65535);
        my $sid = parse_server_scid($buf);
        if (defined $sid && length $sid) {
            $cur_dcid = $sid;
            $replied = 1;
            last;
        }
    }
    if (!$replied) {
        close $sock;
        return 0;
    }

    while ($off <= $nfrags) {
        last unless $send_batch->();
        while ($sel->can_read(0.02)) {
            my $buf;
            $sock->recv($buf, 65535);
        }
    }

    close $sock;
    return $replied;
}

sub read_from {
    my ($path, $off) = @_;
    open my $fh, '<', $path or return '';
    seek $fh, $off, 0;
    local $/;
    my $c = <$fh>;
    close $fh;
    return defined $c ? $c : '';
}

sub log_wait {
    my ($path, $off, $re, $timeout) = @_;
    my $tries = int($timeout / 0.05);
    while ($tries-- > 0) {
        return 1 if read_from($path, $off) =~ $re;
        select undef, undef, undef, 0.05;
    }
    return 0;
}

sub binary_contains {
    my ($path, $needle) = @_;
    open my $fh, '<:raw', $path or die "cannot open $path: $!";
    my $tail = '';
    my $found = 0;
    while (my $n = read($fh, my $buf, 1 << 20)) {
        my $chunk = $tail . $buf;
        if (index($chunk, $needle) >= 0) { $found = 1; last; }
        $tail = substr($chunk, -length $needle);
    }
    close $fh;
    return $found;
}

# ---------------------------------------------------------------- self-test

is(unpack('H*', aes128_encrypt_block(
        aes128_expand_key(pack('H*', '000102030405060708090a0b0c0d0e0f')),
        pack('H*', '00112233445566778899aabbccddeeff'))),
   '69c4e0d86a7b0430d8cdb78070b4c55a',
   'crypto: AES-128 FIPS-197 C.1');

is(unpack('H*', gcm_encrypt(aes128_expand_key("\0" x 16), "\0" x 12, '', '')),
   '58e2fccefa7e3061367f1d57a4e7455a',
   'crypto: AES-128-GCM NIST test case 1');

my $vec = quic_initial_keys(pack('H*', '8394c8f03e515708'));
is(unpack('H*', $vec->{key}), '1f369613dd76d5467730efcbe3b1a22d',
   'crypto: RFC 9001 A.1 Initial key');
is(unpack('H*', $vec->{iv}), 'fa044b2f42a3fd3b46fb255c',
   'crypto: RFC 9001 A.1 Initial iv');

# ---------------------------------------------------------------- nginx

my $QUICPORT = free_udp_port();

my $dir = tempdir(CLEANUP => 1);
chmod 0755, $dir;
my $logs = File::Spec->catdir($dir, 'logs');
my $certs = File::Spec->catdir($dir, 'certs');
my $tmp = File::Spec->catdir($dir, 'tmp');
make_path($_, { mode => 0755 }) for $logs, $certs, $tmp;

my $cert = File::Spec->catfile($certs, 'server.crt');
my $key = File::Spec->catfile($certs, 'server.key');
my $conf = File::Spec->catfile($dir, 'nginx.conf');
my $error_log = File::Spec->catfile($logs, 'error.log');

my ($co, $ce) = ('', '');
run3(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
      '-subj', '/CN=localhost', '-keyout', $key, '-out', $cert],
     \$nothing, \$co, \$ce);
die "cannot generate test certificate: $ce" if $? != 0;

open my $cfh, '>', $conf or die "cannot write $conf: $!";
print {$cfh} <<"CONF";
worker_processes 1;
daemon off;
error_log $error_log info;
pid $logs/nginx.pid;
events { worker_connections 64; }
http {
    access_log off;
    client_body_temp_path $tmp/client;
    proxy_temp_path $tmp/proxy;
    server {
        listen 127.0.0.1:$QUICPORT quic;
        ssl_certificate $cert;
        ssl_certificate_key $key;
        location / { return 200 "OK\\n"; }
    }
}
CONF
close $cfh;

my ($to, $te) = ('', '');
run3([$nginx, '-p', "$dir/", '-c', $conf, '-t'], \$nothing, \$to, \$te);
ok($? == 0, 'nginx 설정이 유효하다') or diag($to . $te);

my $nginx_pid = fork();
die "cannot fork: $!" unless defined $nginx_pid;
if ($nginx_pid == 0) {
    exec $nginx, '-p', "$dir/", '-c', $conf;
    exit 1;
}

END {
    if ($nginx_pid) {
        kill 'TERM', $nginx_pid;
        for (1 .. 60) {
            last if waitpid($nginx_pid, WNOHANG) == $nginx_pid;
            select undef, undef, undef, 0.1;
        }
        kill 'KILL', $nginx_pid;
        waitpid($nginx_pid, 0);
    }
    $? = 0;
}

my $up = 0;
for (1 .. 100) {
    if (-s $error_log && read_from($error_log, 0) =~ /start worker process/) {
        $up = 1;
        last;
    }
    select undef, undef, undef, 0.1;
}
ok($up, 'nginx 기동') or diag(read_from($error_log, 0));
if (!$up) { done_testing(); exit; }

my $CAP_RE = qr/quic level:\d+ too many buffered crypto fragments \((\d+), limit (\d+)\)/;

# 1) Control: a small number of fragments is accepted and never trips the cap.
ok(send_fragments($QUICPORT, 100), '1) 100 조각 QUIC Initial 연결 수락 (서버 응답)');

# 2) Well past the cap: the CRYPTO reassembly cap closes the connection.
ok(send_fragments($QUICPORT, 1300), '2) 1300 조각 연결도 첫 패킷까지는 수락');
ok(log_wait($error_log, 0, $CAP_RE, 5), '2) CRYPTO 조각 상한 초과 로그가 남는다')
    or diag(read_from($error_log, 0));

my ($nfrags, $limit) = read_from($error_log, 0) =~ $CAP_RE;
is($nfrags, 1024, '2) 상한 도달 시 조각 수 1024');
is($limit, 1024, '2) 상한값 NGX_QUIC_CRYPTO_RECV_CHAIN_MAX = 1024');

# 3) Boundary of the current chain accounting: 1022 fragments fit (the chain
#    is 1024 links: a hole byte, the data links and the remainder), 1023 do
#    not.  This is what the patch documents as "at most 1024 links".
my $mark = -s $error_log;
ok(send_fragments($QUICPORT, 1022), '3) 1022 조각 연결 수락');
select undef, undef, undef, 0.5;
unlike(read_from($error_log, $mark), $CAP_RE, '3) 1022 조각은 상한에 닿지 않는다');

$mark = -s $error_log;
ok(send_fragments($QUICPORT, 1023), '3) 1023 조각 연결 수락');
ok(log_wait($error_log, $mark, $CAP_RE, 5), '3) 1023 조각은 상한을 넘는다')
    or diag(read_from($error_log, $mark));

# 4) The patch itself must stay compiled in.  The stream cap cannot be
#    exercised without a completed handshake (HTTP/3 STREAM frames need
#    1-RTT keys), so its log strings are checked directly; the strings are
#    the only visible marker of the stream side of the patch.
for my $needle (
    'too many buffered crypto fragments',
    'QUIC too many buffered crypto fragments',
    'too many buffered fragments',
    'stream fragment cap saturated at',
) {
    ok(binary_contains($nginx, $needle),
       "4) 바이너리에 상한 문자열이 있다: $needle");
}

done_testing();
