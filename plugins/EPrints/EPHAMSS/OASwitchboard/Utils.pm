=head1 NAME

EPrints::EPHAMSS::OASwitchboard::Utils - OA Switchboard API client

=head1 DESCRIPTION

Thin client for the OA Switchboard v2 API
(L<https://bitbucket.org/oaswitchboard/api/src/master/README.md>). Follows
the same shape as C<EPrints::FundersAdvanced::Utils>: plain
C<LWP::UserAgent>/C<HTTP::Request>, a polite identifying C<User-Agent>
header, defensive JSON decoding that logs and returns a falsy sentinel
rather than dying.

All OA Switchboard specific knowledge (auth flow, endpoint paths, pagination,
and the fact that the API has I<no> server-side date-range filter on message
listing) lives here, not in the base plugin or in
L<EPrints::Plugin::EPHAMSS::Harvester::OASwitchboard>.

=cut

package EPrints::EPHAMSS::OASwitchboard::Utils;

use strict;
use LWP::UserAgent;
use HTTP::Request;
use JSON;

=item $header = user_agent_header( $repo )

Builds the polite, identifying C<User-Agent> header value: archive name, host
and admin contact, as required by OA Switchboard's API etiquette (and by
EPHAMSS convention generally - see C<EPrints::FundersAdvanced::Utils>).

=cut

sub user_agent_header
{
	my( $repo ) = @_;

	my $archive_name = $repo->phrase( "archive_name" );

	return $archive_name . " (" . $repo->config( "host" ) . "; mailto:" . $repo->config( "adminemail" ) . ")";
}

=item $token = authorize( $repo, $source )

Calls C<POST /v2/authorize> with the C<email>/C<password> credentials stored
on C<$source> (see C<EPrints::DataObj::EPHAMSS::Source/credential>). Returns
the JWT token on success, or C<undef> (after logging) on failure.

A fresh token is requested per harvest run rather than cached across runs -
OA Switchboard's tokens are short-lived and a harvest runs at most a few
times a day per source.

=cut

sub authorize
{
	my( $repo, $source ) = @_;

	my $email = $source->credential( "email" );
	my $password = $source->credential( "password" );

	if( !EPrints::Utils::is_set( $email ) || !EPrints::Utils::is_set( $password ) )
	{
		$repo->log( "EPHAMSS::OASwitchboard: source " . $source->id . " is missing email/password credentials" );
		return undef;
	}

	my $url = $source->value( "api_endpoint" ) . "/v2/authorize";

	my $ua = LWP::UserAgent->new;

	my $req = HTTP::Request->new( POST => $url );
	$req->header( "Content-Type" => "application/json" );
	$req->header( "Accept" => "application/json" );
	$req->header( "User-Agent" => user_agent_header( $repo ) );
	$req->content( JSON::encode_json( { email => $email, password => $password } ) );

	my $res = $ua->request( $req );
	if( !$res->is_success )
	{
		$repo->log( "EPHAMSS::OASwitchboard: authorize failed for source " . $source->id . ": " . $res->code . " " . $res->content );
		return undef;
	}

	my $content = eval { JSON::decode_json( $res->content ) };
	if( $@ || !defined $content || !EPrints::Utils::is_set( $content->{token} ) )
	{
		$repo->log( "EPHAMSS::OASwitchboard: could not decode authorize response for source " . $source->id . ": $@" );
		return undef;
	}

	return $content->{token};
}

=item $result = fetch_messages_page( $repo, $source, $token, %opts )

Calls C<GET /v2/messages> for one page. C<%opts> may include C<startrow>,
C<maxrows>, C<filter>, C<orderby>, C<orderdir>, C<address> - see the API
README for accepted values; unset options are left at the API's own
defaults.

Returns the decoded C<{ total => ..., messages => [...] }> hashref, or
C<undef> (after logging) on failure.

=cut

sub fetch_messages_page
{
	my( $repo, $source, $token, %opts ) = @_;

	my $url = $source->value( "api_endpoint" ) . "/v2/messages";

	my @qs;
	foreach my $key (qw( startrow maxrows filter orderby orderdir address participant ))
	{
		next if !EPrints::Utils::is_set( $opts{$key} );
		push @qs, "$key=" . EPrints::Utils::url_escape( $opts{$key} );
	}
	$url .= "?" . join( "&", @qs ) if @qs;

	my $ua = LWP::UserAgent->new;

	my $req = HTTP::Request->new( GET => $url );
	$req->header( "Accept" => "application/json" );
	$req->header( "User-Agent" => user_agent_header( $repo ) );
	$req->header( "Authorization" => "Bearer $token" );

	my $res = $ua->request( $req );
	if( !$res->is_success )
	{
		$repo->log( "EPHAMSS::OASwitchboard: GET /v2/messages failed for source " . $source->id . ": " . $res->code . " " . $res->content );
		return undef;
	}

	my $content = eval { JSON::decode_json( $res->content ) };
	if( $@ || !defined $content )
	{
		$repo->log( "EPHAMSS::OASwitchboard: could not decode /v2/messages response for source " . $source->id . ": $@" );
		return undef;
	}

	return $content;
}

=item @messages = fetch_messages_in_window( $repo, $source, $from_date, $to_date )

Fetches every C<p1> (publication) message addressed to this repository's
institution (C<$c-E<gt>{ephamss}-E<gt>{institution}-E<gt>{ror_id}>) whose
C<created> timestamp falls within C<[$from_date, $to_date]> (both
C<YYYY-MM-DD>, inclusive).

OA Switchboard's C</v2/messages> endpoint has no C<fromDate>/C<toDate> query
parameters (unlike its reporting endpoint), so this pages through results
ordered newest-first (C<orderby=created&orderdir=desc>) and stops as soon as
a page's oldest message is older than C<$from_date> - avoiding a full-history
walk on every harvest.

Dies (propagating up to L<EPrints::Plugin::EPHAMSS::Harvester/run>, which
logs a single C<error> transaction) if authorization fails or the first page
can't be fetched, since that means the whole run failed, not just one
record. Only C<p1> messages are returned - C<p2>/C<e1>/C<e2> messages are
not (yet) candidate-worthy and are silently skipped, not counted as errors.

=cut

sub fetch_messages_in_window
{
	my( $repo, $source, $from_date, $to_date ) = @_;

	my $token = authorize( $repo, $source );
	die "could not authorize with OA Switchboard\n" if !defined $token;

	my $address = $repo->config( "ephamss", "institution", "ror_id" );

	my $maxrows = $source->parameter( "maxrows" ) || 50;

	my @matched;
	my $startrow = 1;
	my $page = 0;

	while( 1 )
	{
		$page++;
		my $result = fetch_messages_page( $repo, $source, $token,
			startrow => $startrow,
			maxrows => $maxrows,
			filter => "p-messages",
			orderby => "created",
			orderdir => "desc",
			address => $address,
		);
		die "could not fetch /v2/messages (page $page)\n" if !defined $result;

		my $messages = $result->{messages} || [];
		last if !@$messages;

		foreach my $message (@$messages)
		{
			my $created = substr( $message->{created} || "", 0, 10 ); # YYYY-MM-DD

			next if $created lt $from_date; # older than the window: skip (paging stops below)
			next if $created gt $to_date; # newer than the window (still churning): skip, keep paging
			next if !defined $message->{header} || ( $message->{header}->{type} || "" ) ne "p1";

			push @matched, $message;
		}

		# messages are ordered newest-first, so once the oldest message on this
		# page is below the window there's nothing left to find on later pages
		my $last_created = substr( $messages->[-1]->{created} || "", 0, 10 );
		last if $last_created lt $from_date;

		$startrow += scalar( @$messages );
		last if $startrow > ( $result->{total} || 0 );
	}

	return @matched;
}

1;

=head1 COPYRIGHT

=for COPYRIGHT BEGIN

Copyright 2026 CoSector, University of London.

=for COPYRIGHT END

=for LICENSE BEGIN

This file is part of EPHAMSS, an ingredient for EPrints L<http://www.eprints.org/>.

=for LICENSE END
