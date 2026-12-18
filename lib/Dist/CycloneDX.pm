package Dist::CycloneDX;

use v5.20;
use Moo;

use Email::Address::XS;
use Hash::Case::Lower;
use Module::Load  qw( load );
use JSON::MaybeXS qw( decode_json );
use SBOM::CycloneDX::Component;
use SBOM::CycloneDX::License;
use SBOM::CycloneDX::OrganizationalContact;
use SBOM::CycloneDX::Util qw(cpan_meta_to_spdx_license);
use Scalar::Util          qw( blessed );
use Types::Common         qw( HashRef InstanceOf StrMatch );
use URI::PackageURL;
use URI::Template;

use experimental qw( signatures );

our $VERSION = 'v0.1.0';

has user_agent => (
    is      => 'lazy',
    isa     => InstanceOf [qw( HTTP::Tiny LWP::UserAgent )],
    builder => sub($self) {
        load "HTTP::Tiny";
        return HTTP::Tiny->new;
    },
);

# Based on Types::Dist DistVersion but the version is optional
# SPDX-SnippetBegin
# SPDX-SnippetCopyrightText: 2019 by Renee Baecker
# SPDX-License-Identifier: The Artistic License 2.0 (GPL Compatible)

my $name_re    = qr{ ([A-Za-z][A-Za-z0-9]*) ( - [A-Za-z0-9]+ )* }xmns;
my $version_re = qr{ v? ( [0-9]+ ( \. [0-9]+ )* ) }xmns;

# SPDX-SnippetEnd

has name => (
    is       => 'ro',
    isa      => StrMatch [$name_re],
    required => 1,
);

has version => (
    is        => 'ro',
    isa       => StrMatch [$version_re],
    predicate => 1,
);

has metadata => (
    is  => 'lazy',
    isa => HashRef,
    builder => \&_get_metadata_from_metacpan,
);

sub _get_metadata_from_metacpan($self) {

    my $tmpl = URI::Template->new(
        $self->has_version
        ? "https://fastapi.metacpan.org/release/_search?q=distribution:{dist}+AND+version:{version}"
        : "https://fastapi.metacpan.org/release/{dist}"
    );

    my $uri = $tmpl->process( dist => $self->name, version => $self->has_version ? $self->version : undef );

    my @headers = ( Accept => 'application/json', 'User-Agent' => sprintf( 'Perl-%s-%s', __PACKAGE__, $VERSION ), );

    my $data;

    if ( $self->user_agent->isa("HTTP::Tiny") ) {
        my $res = $self->user_agent->get( $uri, { headers => { @headers } } ) or return undef;
        return undef unless $res->{success};
        $data = decode_json( $res->{content} );
    }
    else {
        my $res = $self->user_agent->get( $uri, \@headers ) or return undef;
        return undef unless $res->is_success;
        $data = decode_json( $res->decoded_content );
    }

    if ($self->has_version) {
        $data = $data->{hits}{hits}[0]->{_source};
    }

    return $data;
}

has component => (
    is      => 'lazy',
    isa     => InstanceOf ['SBOM::CycloneDX::Component'],
    builder => \&_build_component,
);

sub _build_component($self) {

    my $meta = $self->metadata;

    my $purl = URI::PackageURL->new(
        type    => 'cpan',
        name    => $meta->{distribution},
        version => $self->has_version ? $self->version : $meta->{version},
    );

    my $dist   = $purl->name;
    my $module = $meta->{main_module};

    tie my (%simple_resource), "Hash::Case::Lower";

    $simple_resource{$_} = "website"          for qw( homepage );
    $simple_resource{$_} = "mailing-list"     for qw( x_mailing_list x_mailing_list );
    $simple_resource{$_} = "social"           for qw( x_mastodon x_twitter );
    $simple_resource{$_} = "documentation"    for qw( x_wiki );
    $simple_resource{$_} = "security-contact" for qw( x_security_contact );

    my @externs = (
        SBOM::CycloneDX::ExternalReference->new( type => 'website',             url => "https://metacpan.org/dist/${dist}" ),
        SBOM::CycloneDX::ExternalReference->new( type => 'documentation',       url => "https://metacpan.org/pod/${module}" ),
        SBOM::CycloneDX::ExternalReference->new( type => 'source-distribution', url => $meta->{download_url} ),
    );

    if ( $meta->{changes_file} ) {
        push @externs,
          SBOM::CycloneDX::ExternalReference->new( type => 'release-notes', url => "https://metacpan.org/dist/${dist}/changes" );
    }

    my $res = $meta->{resources};

    if ( my $repo = $res->{repository} ) {
        push @externs, SBOM::CycloneDX::ExternalReference->new( type => 'vcs', url => $repo->{web} || $repo->{url} );
    }

    if ( my $bugs = $res->{bugtracker} ) {
        push @externs, SBOM::CycloneDX::ExternalReference->new( type => 'issue-tracker', url => $bugs->{web} );
    }

    for my $key ( keys %simple_resource ) {
        if ( my $url = $res->{$key} // $res->{ ucfirst $key } // $res->{ ucfirst( $key =~ s/^x_//r ) } ) {
            push @externs, SBOM::CycloneDX::ExternalReference->new( type => $simple_resource{$key}, url => $url );
        }
    }

    my $component = SBOM::CycloneDX::Component->new(
        name        => $purl->name,
        version     => $purl->version,
        description => $meta->{abstract},
        type        => 'library',
        bom_ref     => join( '@', $purl->name, $purl->version ),
        purl        => $purl,
        group       => 'CPAN',
        licenses    => [ map { SBOM::CycloneDX::License->new( cpan_meta_to_spdx_license($_) ) } $meta->{license}->@* ],
        authors     => [
            map { SBOM::CycloneDX::OrganizationalContact->new( name => $_->phrase, email => $_->address ) }
            map { Email::Address::XS->parse($_) } $meta->{metadata}{author}->@*
        ],
        external_references => [ sort { $a->type cmp $b->type } @externs ]
    );

    return $component;
}

1;
