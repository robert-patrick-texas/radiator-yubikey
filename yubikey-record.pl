# yubikey-record.pl - One line of JSON for each login and each accounting
# record. Radiator runs it: it is the LogFormatHook of the <AuthLog FILE>,
# and the AcctLogFileFormatHook of the accounting Handlers, in
# radiator.example.conf and radiator-groups.example.conf. Install it with
# either one:
#
#   sudo install -m 0644 yubikey-record.pl /etc/radiator/yubikey-record.pl
#
# Radiator reads it only when it starts. Without the file, Radiator starts
# too: it logs an error, and writes no JSON.
#
# The fields, in this order:
#   time          when Radiator wrote the line, in UTC, to the microsecond
#   server        the RADIUS server's host name
#   type          login or accounting
#   protocol      radius or tacacs
#   event         accepted or refused; start, stop or update
#   user          the account, as the device sent it
#   reason        why a login was refused
#   command       the command, with its arguments (TACACS+ accounting)
#   device        the address that the request came from
#   device_group  the Identifier of the device's <Client> clause
#   from          the person's address, as the device sent it; or empty
#   session       the session's ID (accounting)
#   session_time  how long the session has lasted, in seconds
#   bytes_in      the bytes that the device got from the person in it
#   bytes_out     the bytes that it sent to the person
#                 (RADIUS accounting, when the device sends them)
#   avpairs       the cisco-avpairs, as the device sent them (accounting)
#   cut           true when the line leaves something out
#
# A line has 8000 bytes at most, with its newline. Radiator's processes all
# add to one file: each line goes there in one piece, and Perl writes in
# pieces of 8 KB. A longer record first loses its avpairs, then the end of
# its longest text, and gets cut. A byte that isn't UTF-8 shows as \xHH.
#
# The microseconds keep the lines of two equal events apart, such as one
# account refused twice in a second. rsyslog, as Ubuntu sets it up, passes on
# only the first of several equal lines.
#
# No field holds the password, the PIN or the OTP of a login. A command is
# written as the device sent it, also when somebody typed a password in it.
#
# (No backslash before three digits here: Radiator would replace them.)

use strict;
use warnings;
use Encode ();
use JSON::PP ();
use POSIX ();
use Time::HiRes ();

my $max = 7999;    # bytes, without the newline
my $i = 0;
my %order = map { $_ => $i++ } qw(time server type protocol event user reason command
                                  device device_group from session session_time bytes_in bytes_out
                                  avpairs cut);
my $json = JSON::PP->new->utf8->sort_by(sub { $order{$JSON::PP::a} <=> $order{$JSON::PP::b} });
my %event = (alive => 'update', 'interim-update' => 'update');

# The bytes of a value, as text.
my $text = sub {
    my $v = shift // '';
    utf8::encode($v) if utf8::is_utf8($v);
    return Encode::decode('UTF-8', $v, Encode::FB_PERLQQ);
};

sub {
    # For a login: the result, the reason, the request and its trace ID.
    # For an accounting record: the request.
    my ($p, $result, $reason) = ref $_[0] ? $_[0] : @_[2, 0, 1];
    my ($s, $us) = Time::HiRes::gettimeofday();
    my %r = (
        time         => POSIX::strftime('%Y-%m-%dT%H:%M:%S', gmtime $s) . sprintf('.%06dZ', $us),
        server       => $text->($main::hostname),
        protocol     => $text->($p->get_attr('YubiKey-Via') // 'radius'),
        user         => $text->($p->getOriginalUserName // $p->get_attr('User-Name')),
        device       => $text->(Radius::Util::inet_ntop($p->{RecvFromAddress})),
        device_group => $text->($p->{Client}{Identifier}),
        from         => $text->($p->get_attr('Calling-Station-Id')),
    );
    if (defined $result) {
        $r{type} = 'login';
        $r{event} = $result == $main::ACCEPT ? 'accepted' : 'refused';
        $r{reason} = $text->($reason) if $result != $main::ACCEPT;
    } else {
        my $status = lc($p->get_attr('Acct-Status-Type') // '');
        my @av = map { $text->($_) } $p->get_attr('cisco-avpair');
        # The command's arguments are in pairs of their own, and its end is
        # a <cr>: cmd=show, cmd-arg=version, cmd-arg=<cr>. Or all of it is
        # in one: cmd=show version <cr>.
        my ($cmd) = map { /^cmd=(.+)/s } @av;
        $r{type} = 'accounting';
        $r{event} = $event{$status} // $text->($status);
        $r{command} = join(' ', $cmd, map { /^cmd-arg=(.*)/s } @av) =~ s/ <cr>\z//r if defined $cmd;
        $r{session} = $text->($p->get_attr('Acct-Session-Id'));
        $r{avpairs} = \@av if @av;
        # A count of bytes starts again at 4 GB, and the device counts how
        # often, in Gigawords.
        my $number = sub { ($p->get_attr($_[0]) // '') =~ /^([0-9]{1,10})\z/ ? $1 + 0 : undef };
        my %n = (session_time => $number->('Acct-Session-Time'));
        foreach (['bytes_in', 'Input'], ['bytes_out', 'Output']) {
            my ($name, $way) = @$_;
            my ($bytes, $times) = map { $number->("Acct-$way-$_") } qw(Octets Gigawords);
            $n{$name} = $bytes + ($times // 0) * 2**32 if defined $bytes;
        }
        foreach (keys %n) { $r{$_} = $n{$_} if defined $n{$_} }
    }

    my $line = $json->encode(\%r);
    if (length $line > $max) {
        delete $r{avpairs};
        $r{cut} = JSON::PP::true();
        # A character takes 6 bytes at most, so this cuts no more than it must.
        # Of two texts as long, the name decides: the order of keys is random.
        while ((my $over = length($line = $json->encode(\%r)) - $max) > 0) {
            my ($long) = sort { length $r{$b} <=> length $r{$a} or $a cmp $b } grep { !ref $r{$_} } keys %r;
            substr($r{$long}, -int($over / 6) - 1) = '';
        }
    }
    return $line;
}
