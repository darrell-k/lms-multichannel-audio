package Plugins::MultichannelAudio::Format::MP4;

use strict;
use warnings;

use Encode ();
use Fcntl qw(SEEK_SET SEEK_END);

# Standard ID3v1 genre table (0-based; MP4 'gnre' atom stores 1-based index)
my @ID3V1_GENRES = (
	'Blues', 'Classic Rock', 'Country', 'Dance', 'Disco', 'Funk', 'Grunge',
	'Hip-Hop', 'Jazz', 'Metal', 'New Age', 'Oldies', 'Other', 'Pop', 'R&B',
	'Rap', 'Reggae', 'Rock', 'Techno', 'Industrial', 'Alternative', 'Ska',
	'Death Metal', 'Pranks', 'Soundtrack', 'Euro-Techno', 'Ambient',
	'Trip-Hop', 'Vocal', 'Jazz+Funk', 'Fusion', 'Trance', 'Classical',
	'Instrumental', 'Acid', 'House', 'Game', 'Sound Clip', 'Gospel', 'Noise',
	'AlternRock', 'Bass', 'Soul', 'Punk', 'Space', 'Meditative',
	'Instrumental Pop', 'Instrumental Rock', 'Ethnic', 'Gothic', 'Darkwave',
	'Techno-Industrial', 'Electronic', 'Pop-Folk', 'Eurodance', 'Dream',
	'Southern Rock', 'Comedy', 'Cult', 'Gangsta', 'Top 40', 'Christian Rap',
	'Pop/Funk', 'Jungle', 'Native American', 'Cabaret', 'New Wave',
	'Psychedelic', 'Rave', 'Showtunes', 'Trailer', 'Lo-Fi', 'Tribal',
	'Acid Punk', 'Acid Jazz', 'Polka', 'Retro', 'Musical', 'Rock & Roll',
	'Hard Rock', 'Folk', 'Folk-Rock', 'National Folk', 'Swing', 'Fast Fusion',
	'Bebob', 'Latin', 'Revival', 'Celtic', 'Bluegrass', 'Avantgarde',
	'Gothic Rock', 'Progressive Rock', 'Psychedelic Rock', 'Symphonic Rock',
	'Slow Rock', 'Big Band', 'Chorus', 'Easy Listening', 'Acoustic', 'Humour',
	'Speech', 'Chanson', 'Opera', 'Chamber Music', 'Sonata', 'Symphony',
	'Booty Bass', 'Primus', 'Porn Groove', 'Satire', 'Slow Jam', 'Club',
	'Tango', 'Samba', 'Folklore', 'Ballad', 'Power Ballad', 'Rhythmic Soul',
	'Freestyle', 'Duet', 'Punk Rock', 'Drum Solo', 'A capella', 'Euro-House',
	'Dance Hall', 'Goa', 'Drum & Bass', 'Club-House', 'Hardcore', 'Terror',
	'Indie', 'BritPop', 'Negerpunk', 'Polsk Punk', 'Beat',
	'Christian Gangsta Rap', 'Heavy Metal', 'Black Metal', 'Crossover',
	'Contemporary Christian', 'Christian Rock', 'Merengue', 'Salsa',
	'Thrash Metal', 'Anime', 'JPop', 'Synthpop', 'Abstract', 'Art Rock',
	'Baroque', 'Bhangra', 'Big Beat', 'Breakbeat', 'Chillout', 'Downtempo',
	'Dub', 'EBM', 'Eclectic', 'Electro', 'Electroclash', 'Emo',
	'Experimental', 'Garage', 'Global', 'IDM', 'Illbient', 'Industro-Goth',
	'Jam Band', 'Krautrock', 'Leftfield', 'Lounge', 'Math Rock',
	'New Romantic', 'Nu-Breakz', 'Post-Punk', 'Post-Rock', 'Psytrance',
	'Shoegaze', 'Space Rock', 'Trop Rock', 'World Music', 'Neoclassical',
	'Audiobook', 'Audio Theatre', 'Neue Deutsche Welle', 'Podcast',
	'Indie Rock', 'G-Funk', 'Dubstep', 'Garage Rock', 'Psybient',
);

# Canonical atom-to-LMS tag mapping matching Slim::Formats::Movie
my %ATOM_MAP = (
	"\xA9nam" => 'TITLE',
	"\xA9ART" => 'ARTIST',
	'aART'    => 'ALBUMARTIST',
	"\xA9alb" => 'ALBUM',
	"\xA9day" => 'YEAR',
	"\xA9gen" => 'GENRE',
	"\xA9wrt" => 'COMPOSER',
	"\xA9con" => 'CONDUCTOR',
	"\xA9cmt" => 'COMMENT',
	"\xA9lyr" => 'LYRICS',
	"\xA9wrk" => 'WORK',
	"\xA9grp" => 'GROUPING',
	"\xA9mvn" => 'MOVEMENTNAME',
	"\xA9mvi" => 'MOVEMENTNUM',
	"\xA9mvc" => 'MOVEMENTTOTAL',
	"\xA9too" => 'ENCODER',
	'soaa'    => 'ALBUMARTISTSORT',
	'soal'    => 'ALBUMSORT',
	'soar'    => 'ARTISTSORT',
	'soco'    => 'COMPOSERSORT',
	'sonm'    => 'TITLESORT',
	'tmpo'    => 'BPM',
	'cpil'    => 'COMPILATION',
);

# Freeform ----:com.apple.iTunes:<name> mappings matching Slim::Formats::Movie
my %FREEFORM_MAP = (
	'musicbrainz album id'        => 'MUSICBRAINZ_ALBUM_ID',
	'musicbrainz album type'      => 'RELEASETYPE',
	'musicbrainz artist id'       => 'MUSICBRAINZ_ARTIST_ID',
	'musicbrainz album artist'    => 'ALBUMARTIST',
	'musicbrainz album artist id' => 'MUSICBRAINZ_ALBUMARTIST_ID',
	'musicbrainz track id'        => 'MUSICBRAINZ_ID',
	'musicbrainz sortname'        => 'ARTISTSORT',
	'musicbrainz album status'    => 'MUSICBRAINZ_ALBUM_STATUS',
	'musicbrainz release group id'=> 'MUSICBRAINZ_RELEASEGROUP_ID',
	'itunnorm'                    => 'ITUNNORM',
);

# Valid child box types inside a 'meta' FullBox (used to verify 4-byte version/flags offset)
my %META_CHILD_TYPES = map { $_ => 1 } qw(hdlr ilst keys free mhdr dinf idat pitm iinf iref);

# Parse MP4/M4A metadata atoms (moov/udta/meta/ilst and moov/meta/ilst) and optional cover art.
# Options: { with_cover => 0|1 }
sub parse {
	my ($class, $path, $opts) = @_;
	$opts ||= {};
	return undef unless defined $path && -f $path;

	open my $fh, '<:raw', $path or return undef;
	my $file_size = -s $fh;
	if (!$file_size || $file_size < 16) {
		close $fh;
		return undef;
	}

	my $moov = _find_box($fh, 0, $file_size, 'moov');
	if (!$moov) {
		close $fh;
		return undef;
	}

	my $state = {
		tags       => {},
		raw_tags   => {},
		has_cover  => 0,
		cover_len  => 0,
		cover_art  => undef,
		with_cover => $opts->{with_cover} ? 1 : 0,
	};

	# Inspect moov/udta/meta/ilst (standard iTunes/Mp3tag/Picard/ffmpeg location)
	my $udta = _find_box($fh, $moov->{data_start}, $moov->{end}, 'udta');
	if ($udta) {
		my $meta = _find_box($fh, $udta->{data_start}, $udta->{end}, 'meta');
		if ($meta) {
			_parse_meta_box($fh, $meta, $state);
		}
	}

	# Also inspect moov/meta/ilst if present (some ISO BMFF muxers place meta directly under moov)
	my $direct_meta = _find_box($fh, $moov->{data_start}, $moov->{end}, 'meta');
	if ($direct_meta) {
		_parse_meta_box($fh, $direct_meta, $state);
	}

	close $fh;

	return {
		tags      => $state->{tags},
		raw_tags  => $state->{raw_tags},
		has_cover => $state->{has_cover} ? 1 : 0,
		cover_len => $state->{cover_len} || 0,
		cover_art => $state->{cover_art},
	};
}

# Convenience helper to extract raw embedded 'covr' image bytes
sub extract_cover {
	my ($class, $path) = @_;
	my $meta = $class->parse($path, { with_cover => 1 });
	return ($meta && defined $meta->{cover_art} && length($meta->{cover_art}) > 0)
		? $meta->{cover_art}
		: undef;
}

sub _read_box_header {
	my ($fh, $pos, $limit) = @_;
	return undef if $pos + 8 > $limit;
	seek($fh, $pos, SEEK_SET) or return undef;
	my $hdr;
	return undef unless read($fh, $hdr, 8) == 8;
	my ($size, $type) = unpack('N a4', $hdr);
	my $hdr_len = 8;

	if ($size == 1) {
		return undef if $pos + 16 > $limit;
		my $ext;
		return undef unless read($fh, $ext, 8) == 8;
		my ($hi, $lo) = unpack('N2', $ext);
		$size    = ($hi * 4294967296) + $lo;
		$hdr_len = 16;
	} elsif ($size == 0) {
		$size = $limit - $pos;
	}

	return undef if $size < $hdr_len;
	my $end = $pos + $size;
	return undef if $end > $limit;

	return {
		type       => $type,
		start      => $pos,
		data_start => $pos + $hdr_len,
		end        => $end,
	};
}

sub _find_box {
	my ($fh, $start, $limit, $target) = @_;
	my $pos   = $start;
	my $guard = 0;
	while ($pos + 8 <= $limit && ++$guard <= 512) {
		my $box = _read_box_header($fh, $pos, $limit) or last;
		return $box if $box->{type} eq $target;
		last if $box->{end} <= $pos;
		$pos = $box->{end};
	}
	return undef;
}

sub _parse_meta_box {
	my ($fh, $meta, $state) = @_;
	my $start = $meta->{data_start};
	my $end   = $meta->{end};
	return if ($end - $start) < 12;

	# Standard ISOBMFF 'meta' is a FullBox (4-byte version/flags before child boxes).
	# Fall back to offset 0 only if +4 does not begin a valid child box and +0 does.
	my $child_start = $start + 4;
	my $probe4 = _read_box_header($fh, $child_start, $end);
	if (!$probe4 || !$META_CHILD_TYPES{$probe4->{type}}) {
		my $probe0 = _read_box_header($fh, $start, $end);
		if ($probe0 && $META_CHILD_TYPES{$probe0->{type}}) {
			$child_start = $start;
		}
	}

	my $ilst = _find_box($fh, $child_start, $end, 'ilst') or return;
	_parse_ilst_box($fh, $ilst->{data_start}, $ilst->{end}, $state);
}

sub _parse_ilst_box {
	my ($fh, $start, $end, $state) = @_;
	my $pos   = $start;
	my $guard = 0;

	while ($pos + 8 <= $end && ++$guard <= 2048) {
		my $item = _read_box_header($fh, $pos, $end) or last;
		_parse_ilst_item($fh, $item, $state);
		last if $item->{end} <= $pos;
		$pos = $item->{end};
	}
}

sub _parse_ilst_item {
	my ($fh, $item, $state) = @_;
	my $atom  = $item->{type};
	my $pos   = $item->{data_start};
	my $end   = $item->{end};
	my $guard = 0;

	my ($mean, $name);
	my @datas;

	while ($pos + 8 <= $end && ++$guard <= 128) {
		my $sub = _read_box_header($fh, $pos, $end) or last;
		my $stype = $sub->{type};
		my $slen  = $sub->{end} - $sub->{data_start};

		if ($stype eq 'mean' && $slen >= 4 && $slen <= 4096) {
			seek($fh, $sub->{data_start} + 4, SEEK_SET);
			my $buf;
			if (read($fh, $buf, $slen - 4) == ($slen - 4)) {
				$mean = _decode_utf8($buf);
			}
		} elsif ($stype eq 'name' && $slen >= 4 && $slen <= 4096) {
			seek($fh, $sub->{data_start} + 4, SEEK_SET);
			my $buf;
			if (read($fh, $buf, $slen - 4) == ($slen - 4)) {
				$name = _decode_utf8($buf);
			}
		} elsif ($stype eq 'data' && $slen >= 8) {
			# Guard against huge non-cover boxes; allow up to 32 MB for embedded 'covr' art
			my $max_len = ($atom eq 'covr') ? (32 * 1024 * 1024) : (256 * 1024);
			if ($atom eq 'covr' && !$state->{with_cover}) {
				# Fast metadata-only scan: record cover presence & exact image byte length without loading image
				my $img_len = $slen - 8;
				if ($img_len > 0) {
					$state->{has_cover} = 1;
					$state->{cover_len} ||= $img_len;
				}
			} elsif ($slen <= $max_len) {
				seek($fh, $sub->{data_start}, SEEK_SET);
				my $hdr;
				if (read($fh, $hdr, 8) == 8) {
					my $dtype = unpack('N', substr($hdr, 0, 4)) & 0x00FFFFFF;
					my $vlen  = $slen - 8;
					my $val   = '';
					if ($vlen > 0) {
						next unless read($fh, $val, $vlen) == $vlen;
					}
					push @datas, { type => $dtype, value => $val };
				}
			}
		}

		last if $sub->{end} <= $pos;
		$pos = $sub->{end};
	}

	return unless @datas;

	# Embedded cover art ('covr')
	if ($atom eq 'covr') {
		for my $d (@datas) {
			my $bytes = $d->{value};
			if (defined $bytes && length($bytes) > 0) {
				$state->{has_cover} = 1;
				$state->{cover_len} ||= length($bytes);
				$state->{cover_art} //= $bytes if $state->{with_cover};
				last;
			}
		}
		return;
	}

	# Freeform reverse-DNS atom ('----')
	if ($atom eq '----') {
		return unless defined $name && length $name;
		my $raw_key = (defined $mean && length $mean) ? "----:$mean:$name" : "----:$name";
		my $lc_name = lc($name);
		my $canon   = $FREEFORM_MAP{$lc_name};
		if (!defined $canon) {
			# Strip com.apple.iTunes namespace (matching Slim::Formats::Movie) and uppercase
			if (!defined $mean || lc($mean) eq 'com.apple.itunes') {
				$canon = uc($name);
			} else {
				$canon = uc($name);
			}
		}
		for my $d (@datas) {
			my $decoded = _decode_data_value($d->{type}, $d->{value});
			next unless defined $decoded && length $decoded;
			_add_tag($state->{raw_tags}, $raw_key, $decoded);
			_add_tag($state->{tags}, $canon, $decoded);
		}
		return;
	}

	# Track number / total ('trkn')
	if ($atom eq 'trkn') {
		for my $d (@datas) {
			my $val = $d->{value};
			if (length($val) >= 6) {
				my ($num, $tot) = unpack('x2 n n', $val);
				if ($num && $num > 0) {
					my $raw = ($tot && $tot > 0) ? "$num/$tot" : "$num";
					_add_tag($state->{raw_tags}, 'TRKN', $raw);
					_add_tag($state->{tags}, 'TRACKNUM', $num);
					_add_tag($state->{tags}, 'TRACKTOTAL', $tot) if $tot && $tot > 0;
				}
			}
		}
		return;
	}

	# Disc number / total ('disk')
	if ($atom eq 'disk') {
		for my $d (@datas) {
			my $val = $d->{value};
			if (length($val) >= 6) {
				my ($num, $tot) = unpack('x2 n n', $val);
				if ($num && $num > 0) {
					my $raw = ($tot && $tot > 0) ? "$num/$tot" : "$num";
					_add_tag($state->{raw_tags}, 'DISK', $raw);
					_add_tag($state->{tags}, 'DISC', $num);
					_add_tag($state->{tags}, 'DISCC', $tot) if $tot && $tot > 0;
				}
			}
		}
		return;
	}

	# Pre-defined ID3v1 genre index ('gnre', 1-based)
	if ($atom eq 'gnre') {
		for my $d (@datas) {
			my $val = $d->{value};
			if (length($val) >= 2) {
				my $idx = unpack('n', substr($val, 0, 2));
				if ($idx >= 1 && $idx <= scalar(@ID3V1_GENRES)) {
					my $gname = $ID3V1_GENRES[$idx - 1];
					_add_tag($state->{raw_tags}, 'GNRE', $gname);
					_add_tag($state->{tags}, 'GENRE', $gname);
				}
			}
		}
		return;
	}

	# Standard 4-byte iTunes atoms
	my $raw_key = $atom;
	$raw_key =~ s/^\xA9//;
	$raw_key = uc($raw_key);

	my $canon = $ATOM_MAP{$atom};
	for my $d (@datas) {
		my $decoded = _decode_data_value($d->{type}, $d->{value});
		next unless defined $decoded && length $decoded;
		_add_tag($state->{raw_tags}, $raw_key, $decoded);
		if (defined $canon) {
			_add_tag($state->{tags}, $canon, $decoded);
		}
	}
}

sub _decode_utf8 {
	my ($bytes) = @_;
	return '' unless defined $bytes;
	$bytes =~ s/\x00+$//;
	utf8::decode($bytes);
	return $bytes;
}

sub _decode_data_value {
	my ($dtype, $val) = @_;
	return undef unless defined $val;

	# 1 = UTF-8 text
	if ($dtype == 1) {
		return _decode_utf8($val);
	}
	# 2 = UTF-16BE text
	if ($dtype == 2) {
		my $s = eval { Encode::decode('UTF-16BE', $val) };
		return undef unless defined $s;
		$s =~ s/\x00+$//;
		return $s;
	}
	# 21 = big-endian signed integer
	if ($dtype == 21) {
		my $len = length($val);
		return unpack('c',  $val) if $len == 1;
		return unpack('s>', $val) if $len == 2;
		return unpack('l>', $val) if $len == 4;
		if ($len == 8) {
			my ($hi, $lo) = unpack('l> N', $val);
			return ($hi * 4294967296) + $lo;
		}
		return undef;
	}
	# 22 = big-endian unsigned integer
	if ($dtype == 22) {
		my $len = length($val);
		return unpack('C', $val) if $len == 1;
		return unpack('n', $val) if $len == 2;
		return unpack('N', $val) if $len == 4;
		if ($len == 8) {
			my ($hi, $lo) = unpack('N2', $val);
			return ($hi * 4294967296) + $lo;
		}
		return undef;
	}
	# 0 = implicit (some taggers store 1- or 2-byte ints like cpil/tmpo with type 0)
	if ($dtype == 0) {
		my $len = length($val);
		return unpack('C', $val) if $len == 1;
		return unpack('n', $val) if $len == 2;
		return unpack('N', $val) if $len == 4;
	}

	return undef;
}

sub _add_tag {
	my ($hash, $key, $val) = @_;
	return unless defined $key && length $key && defined $val && length $val;

	if (!exists $hash->{$key}) {
		$hash->{$key} = $val;
		return;
	}

	if (ref $hash->{$key} eq 'ARRAY') {
		for my $existing (@{ $hash->{$key} }) {
			return if $existing eq $val;
		}
		push @{ $hash->{$key} }, $val;
		return;
	}

	return if $hash->{$key} eq $val;
	$hash->{$key} = [ $hash->{$key}, $val ];
}

# CLI self-test helper: perl Format/MP4.pm /path/to/file.m4a [...]
if (!caller && @ARGV) {
	binmode STDOUT, ':utf8';
	for my $file (@ARGV) {
		my $meta = __PACKAGE__->parse($file, { with_cover => 0 });
		if (!$meta) {
			print "Failed to parse: $file\n";
			next;
		}
		print "=== $file ===\n";
		printf "Cover Art : %s (%d bytes)\n", $meta->{has_cover} ? 'YES' : 'NO', $meta->{cover_len};
		print "Canonical Tags:\n";
		for my $k (sort keys %{ $meta->{tags} }) {
			my $v = $meta->{tags}{$k};
			my $s = ref $v eq 'ARRAY' ? join(' | ', @$v) : $v;
			printf "  %-28s : %s\n", $k, $s;
		}
	}
}

1;
