#!/usr/local/cpanel/3rdparty/bin/perl

# cpanel - t/SOURCES-cgi-sys-handler-guard.t   Copyright 2026 WebPros International, LLC
#                                                           All rights reserved.
# copyright@cpanel.net                                         http://cpanel.net
# This code is subject to the cPanel license. Unauthorized copying is prohibited.

# CPANEL-58657 / SEC-78176 guard: SOURCES/ea4_main.default ships
# `ScriptAlias /cgi-sys /usr/local/cpanel/cgi-sys/`, which makes the per-account
# PHP CGI wrappers /usr/local/cpanel/cgi-sys/ea-phpNN directly executable. That
# turns the wrappers into an arbitrary-PHP-execution smuggle: a request that
# reaches ea-phpNN by any path OTHER than a mod_actions dispatch (which sets
# REDIRECT_HANDLER to the application/x-httpd-ea-phpNN mime) can run attacker
# controlled PHP.
#
# The fix inserts, right AFTER the `ScriptAlias /cgi-sys` line, a container that
# only lets the ea-phpNN wrappers run when dispatched by mod_actions:
#
#     <Directory "/usr/local/cpanel/cgi-sys">
#         <Files ~ "^ea-php[0-9]+$">
#             <If "reqenv('REDIRECT_HANDLER') !~ m#^application/x-httpd-ea-php#">
#                 Require all denied
#             </If>
#         </Files>
#     </Directory>
#
# This test checks three things, all tolerant of whitespace and indentation:
#
#   1. Structure: the block sits after the ScriptAlias, nests <Files> > <If> >
#      "Require all denied" inside the cgi-sys <Directory>, and uses no
#      RewriteRule [P] proxy flag.
#   2. Semantics: the <If> condition, evaluated against REDIRECT_HANDLER values,
#      lets the standard EA4 dispatch through and denies everything else. A
#      flipped operator or a loosened regex fails here even though every
#      structural piece is still present.
#   3. Syntax: httpd itself accepts the block (httpd -t against a minimal
#      config). Skipped when this box has no httpd binary and modules.

use strict;
use warnings;

use FindBin;
use File::Temp ();
use IPC::Open3 ();
use Symbol     ();
use Test::More;
use Test::NoWarnings;

my $file = "$FindBin::Bin/../SOURCES/ea4_main.default";

open my $fh, '<', $file or do {
    fail("open $file: $!");
    done_testing();
    exit;
};
my $text = do { local $/; <$fh> };
close $fh;

# Use ok( $text =~ ... ) rather than like(): on failure like() dumps the whole
# (large) template as a diagnostic, which buries the red output; ok() does not.

# ---- 1. structure ---------------------------------------------------------

my ($guard) = $text =~ m{(<\s*Directory\s+["']?/usr/local/cpanel/cgi-sys/?["']?\s*>.*?</\s*Directory\s*>)}is;
ok( defined $guard, 'ea4_main.default has a <Directory> block for /usr/local/cpanel/cgi-sys' );
$guard //= '';

ok(
    $guard =~ m{<\s*Files\s+~\s*["']\^ea-php\[0-9\]\+\$["']\s*>\s*<\s*If\s+"[^"]*"\s*>\s*Require\s+all\s+denied\s*</\s*If\s*>\s*</\s*Files\s*>}is,
    'the guard nests <Files ~ "^ea-php[0-9]+$"> > <If> > "Require all denied"',
);

# The guard must sit AFTER the ScriptAlias /cgi-sys line it protects; a block
# found before it is a sign the match above hit something unrelated.
my $alias_end = $text =~ m{ScriptAlias\s+/cgi-sys\b}g ? pos($text) : undef;
ok(
    defined $alias_end && length $guard && index( $text, $guard ) > $alias_end,
    'the cgi-sys <Directory> guard sits after the ScriptAlias /cgi-sys line',
);

# The guard denies via "Require all denied", NOT via a RewriteRule [P] proxy
# flag, so it cannot trip the EA4-418 per-directory proxy-flag guard (see
# t/SOURCES-no-perdir-proxy-flag.t). Scoped to the guard block: the template
# legitimately uses [P] RewriteRules elsewhere.
ok(
    length $guard && $guard !~ qr{RewriteRule[^\n]*\[[^\]]*P[,\]]},
    'cgi-sys guard uses no RewriteRule [P] proxy flag',
);

# ---- 2. semantics ---------------------------------------------------------

# Pull the operator and regex out of
#   <If "reqenv('REDIRECT_HANDLER') !~ m#...#">
# and evaluate them the way httpd does, so the test checks what the condition
# does rather than only that its pieces are present.
my ($cond) = $guard =~ m{<\s*If\s+"([^"]*)"\s*>}i;
my ( $op, $re );
if ( defined $cond && $cond =~ m{^\s*reqenv\(\s*'REDIRECT_HANDLER'\s*\)\s*(!~|=~)\s*m(\S)(.*?)\2([i]*)\s*$} ) {
    my ( $parsed_op, $re_src, $re_flags ) = ( $1, $3, $4 );
    $re = eval { $re_flags =~ /i/ ? qr/$re_src/i : qr/$re_src/ };
    $op = $parsed_op if $re;
}
ok(
    defined $op,
    q{the <If> condition reads reqenv('REDIRECT_HANDLER') !~ (or =~) m<delim>regex<delim> with a valid regex},
) or diag( 'condition: ' . ( $cond // '(none)' ) );

my @allowed = (
    [ 'application/x-httpd-ea-php81', 'standard EA4 mod_actions dispatch (ea-php81)' ],
    [ 'application/x-httpd-ea-php74', 'standard EA4 mod_actions dispatch (ea-php74)' ],
);
my @denied = (
    [ '',                               'unset: a direct request, or a local redirect out of a CGI or FPM endpoint' ],
    [ 'cgi-script',                     'another handler name' ],
    [ 'application/x-httpd-php',        'a PHP mime that is not an EA4 one' ],
    [ 'x-application/x-httpd-ea-php81', 'an EA4 mime that is not at the start of the value' ],
    [ 'legacy-php',                     'a hand-written Action whose name is not the EA4 mime (documented limit)' ],
);

SKIP: {
    skip 'the <If> condition did not parse', scalar(@allowed) + scalar(@denied) unless defined $op;

    my $denies = sub {
        my ($value) = @_;
        my $matches = $value =~ $re ? 1 : 0;
        return $op eq '!~' ? !$matches : $matches;
    };

    ok( !$denies->( $_->[0] ), "allows REDIRECT_HANDLER='$_->[0]': $_->[1]" ) for @allowed;
    ok( $denies->( $_->[0] ),  "denies REDIRECT_HANDLER='$_->[0]': $_->[1]" ) for @denied;
}

# ---- 3. syntax: httpd accepts the block -----------------------------------

SKIP: {
    my $httpd = _find_httpd();
    skip 'no httpd binary on this box', 1 unless $httpd;
    skip 'no guard block to check',     1 unless length $guard;

    my ( undef, $info ) = _run( $httpd, '-V' );
    my ($root) = $info =~ m{-D\s+HTTPD_ROOT="([^"]+)"};
    skip "could not read HTTPD_ROOT from $httpd -V", 1 unless $root;

    # Load only what the block needs (an MPM and mod_authz_core for Require),
    # and only when it is not compiled in.
    my ( undef, $static ) = _run( $httpd, '-l' );
    my @load;
    if ( $static !~ m{\b(?:prefork|worker|event)\.c\b} ) {
        my ($mpm) = grep { -e "$root/modules/mod_mpm_$_.so" } qw(prefork event worker);
        skip "no MPM module under $root/modules", 1 unless $mpm;
        push @load, "LoadModule mpm_${mpm}_module modules/mod_mpm_$mpm.so";
    }
    if ( $static !~ m{\bmod_authz_core\.c\b} ) {
        skip "no mod_authz_core under $root/modules", 1 unless -e "$root/modules/mod_authz_core.so";
        push @load, 'LoadModule authz_core_module modules/mod_authz_core.so';
    }

    my $dir  = File::Temp::tempdir( CLEANUP => 1 );
    my $conf = "$dir/guard.conf";
    open my $out, '>', $conf or die "write $conf: $!";
    print {$out} join "\n",
      qq{ServerRoot "$root"},
      'ServerName localhost',
      qq{PidFile "$dir/httpd.pid"},
      qq{ErrorLog "$dir/error.log"},
      @load,
      $guard,
      '';
    close $out;

    my ( $rc, $output ) = _run( $httpd, '-t', '-f', $conf );
    is( $rc, 0, "httpd -t accepts the guard block ($httpd)" ) or diag($output);
}

done_testing();

sub _find_httpd {
    for my $bin ( $ENV{EA4_TEST_HTTPD}, '/usr/sbin/httpd', '/usr/local/apache/bin/httpd' ) {
        return $bin if defined $bin && length $bin && -x $bin;
    }
    return;
}

# Run a command without a shell; return (exit status, combined stdout+stderr).
sub _run {
    my @cmd = @_;
    my $out = Symbol::gensym();
    my $pid = IPC::Open3::open3( my $in, $out, undef, @cmd );
    close $in;
    my $output = do { local $/; <$out> };
    waitpid $pid, 0;
    $output //= '';
    return ( $? >> 8, $output );
}
