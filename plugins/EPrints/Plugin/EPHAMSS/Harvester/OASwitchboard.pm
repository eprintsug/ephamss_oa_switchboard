=head1 NAME

EPrints::Plugin::EPHAMSS::Harvester::OASwitchboard - OA Switchboard source
plugin for EPHAMSS

=head1 DESCRIPTION

Implements L<EPrints::Plugin::EPHAMSS::Harvester> against the OA Switchboard
v2 API (L<https://bitbucket.org/oaswitchboard/api/src/master/README.md>).
This class only maps between OA Switchboard's C<p1> (publication) message
shape and an EPrints C<epdata> hashref; the API client itself (auth,
pagination, the from-date/to-date windowing OA Switchboard's own API doesn't
support natively) lives in L<EPrints::EPHAMSS::OASwitchboard::Utils>, kept
separate so it can be reused outside the harvester (e.g. by a future
C<bin/> backfill script) without instantiating a plugin.

=head1 SOURCE CONFIGURATION

An C<ephamss_source> record using this harvester (C<harvester> =
C<OASwitchboard>) expects:

=over 4

=item api_endpoint

C<https://api.oaswitchboard.org> (production) or
C<https://sandboxapi.oaswitchboard.org> (sandbox).

=item credentials: email, password

The OA Switchboard participant account used to obtain a JWT via
C<POST /v2/authorize>.

=item parameters: maxrows (optional)

Page size for C<GET /v2/messages> - defaults to 50 (the API's own default)
if unset.

=back

The institution RoR ID used to filter messages to this repository
(C<address> query parameter) is read from
C<$c-E<gt>{ephamss}-E<gt>{institution}-E<gt>{ror_id}> - it is not duplicated
onto the source record, since it describes the repository, not the source
(see C<ephamss_base>'s C<z_ephamss_config.pl>).

=cut

package EPrints::Plugin::EPHAMSS::Harvester::OASwitchboard;

our @ISA = ( 'EPrints::Plugin::EPHAMSS::Harvester' );

use EPrints::EPHAMSS::OASwitchboard::Utils;
use Digest::MD5;
use JSON;
use Encode;

use strict;

sub new
{
	my( $class, %opts ) = @_;

	my $self = $class->SUPER::new( %opts );

	$self->{name} = "EPHAMSS Harvester: OA Switchboard";

	return $self;
}

=item @messages = $harvester->fetch_records( $from_date, $to_date )

See L<EPrints::EPHAMSS::OASwitchboard::Utils/fetch_messages_in_window>.

=cut

sub fetch_records
{
	my( $self, $from_date, $to_date ) = @_;

	return EPrints::EPHAMSS::OASwitchboard::Utils::fetch_messages_in_window(
		$self->repository, $self->source, $from_date, $to_date );
}

=item $epdata = $harvester->epdata_from_record( $message )

Maps a C<p1> message's C<data> object (article/journal/author metadata) onto
core EPrints eprint fields. Deliberately conservative: only fields with an
unambiguous EPrints equivalent are set. Charges, funder, and grant
information in the message are not mapped onto any eprint field yet (no
EPHAMSS-specific field exists to hold them) - the full message is still
preserved verbatim in the transaction's C<source_data>, so nothing is lost,
just not yet surfaced on the candidate itself.

=cut

sub epdata_from_record
{
	my( $self, $message ) = @_;

	my $data = $message->{data};
	my $article = $data->{article} || {};
	my $journal = $data->{journal} || {};

	my $epdata = {};

	$epdata->{title} = $article->{title} if EPrints::Utils::is_set( $article->{title} );

	$epdata->{type} = eprint_type_from_article_type( $article->{type} );

	$epdata->{ispublished} = "pub";

	my $publication_date = $article->{manuscript} && $article->{manuscript}->{dates}
		? $article->{manuscript}->{dates}->{publication} : undef;
	if( EPrints::Utils::is_set( $publication_date ) )
	{
		$epdata->{date} = $publication_date;
		$epdata->{date_type} = "published";
	}

	if( EPrints::Utils::is_set( $journal->{name} ) )
	{
		$epdata->{publication} = $journal->{name};
	}
	if( EPrints::Utils::is_set( $journal->{issn} ) )
	{
		$epdata->{issn} = $journal->{issn};
	}

	if( EPrints::Utils::is_set( $article->{doi} ) )
	{
		$epdata->{official_url} = $article->{doi};
	}

	my @creators;
	foreach my $author (@{$article->{authors} || $data->{authors} || []})
	{
		next if !EPrints::Utils::is_set( $author->{lastName} );

		my $creator = {
			name => {
				family => $author->{lastName},
				given => $author->{firstName},
			},
		};
		if( EPrints::Utils::is_set( $author->{ORCID} ) && $author->{ORCID} !~ /^0+(-0+)*$/ )
		{
			$creator->{id} = $author->{ORCID};
		}
		push @creators, $creator;
	}
	$epdata->{creators} = \@creators if @creators;

	return $epdata;
}

=item @pids = $harvester->pids_from_record( $message )

DOI (from the article) and ORCID (per author) identifiers, for cross-source
duplicate detection.

=cut

sub pids_from_record
{
	my( $self, $message ) = @_;

	my $data = $message->{data} || {};
	my $article = $data->{article} || {};

	my @pids;
	push @pids, { type => "doi", value => $article->{doi} } if EPrints::Utils::is_set( $article->{doi} );

	foreach my $author (@{$article->{authors} || $data->{authors} || []})
	{
		next if !EPrints::Utils::is_set( $author->{ORCID} ) || $author->{ORCID} =~ /^0+(-0+)*$/;
		push @pids, { type => "orcid", value => $author->{ORCID} };
	}

	return @pids;
}

=item $key = $harvester->record_key( $message )

The article DOI plus the message's C<created> timestamp, so re-fetching a
message is recognised but a later message about the same article is not
mistaken for it. Falls back to the base class's content digest if either is
missing.

=cut

sub record_key
{
	my( $self, $message ) = @_;

	my $doi = $message->{data} && $message->{data}->{article} ? $message->{data}->{article}->{doi} : undef;
	my $created = $message->{created};

	if( EPrints::Utils::is_set( $doi ) && EPrints::Utils::is_set( $created ) )
	{
		my $key = "$created $doi";
		return length( $key ) <= 128 ? $key : Digest::MD5::md5_hex( Encode::encode_utf8( $key ) );
	}

	return $self->SUPER::record_key( $message );
}

=item $date = $harvester->record_date( $message )

When the message was created.

=cut

sub record_date { return $_[1]->{created} }

=item $text = $harvester->source_data_from_record( $message )

Keeps the whole message (header + data) as received, not just the C<data>
half, so the transaction log retains routing information (sender, message
id, C<e1>/C<e2> cross-references) alongside the publication metadata.

=cut

sub source_data_from_record
{
	my( $self, $message ) = @_;

	# characters, not bytes: the database layer does its own UTF-8 encoding
	return JSON->new->encode( $message );
}

=item $type = eprint_type_from_article_type( $article_type )

Best-effort mapping from OA Switchboard's C<article.type> free-text values
(seen in the wild: C<article>, C<book>, C<book chapter>, C<conference
paper>, ...) onto the standard EPrints C<eprint.type> options. Falls back to
C<article> - the commonest case - when the value is unset or unrecognised,
rather than leaving the required field empty.

=cut

sub eprint_type_from_article_type
{
	my( $article_type ) = @_;

	return "article" if !EPrints::Utils::is_set( $article_type );

	my %map = (
		"article" => "article",
		"book" => "book",
		"book chapter" => "book_section",
		"book section" => "book_section",
		"conference paper" => "conference_item",
		"monograph" => "monograph",
		"thesis" => "thesis",
	);

	my $lc = lc( $article_type );
	return $map{$lc} || "article";
}

1;

=head1 COPYRIGHT

=for COPYRIGHT BEGIN

Copyright 2026 CoSector, University of London.

=for COPYRIGHT END

=for LICENSE BEGIN

This file is part of EPHAMSS, an ingredient for EPrints L<http://www.eprints.org/>.

=for LICENSE END
