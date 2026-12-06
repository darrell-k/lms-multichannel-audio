package Plugins::MultichannelAudio::Format::MP4;

use strict;
use warnings;

use Encode ();
use Fcntl qw(SEEK_SET);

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

# Bounded stat-keyed cache ("path|size|mtime") for peek_info() across scan, artwork, and View Tags
my %PEEK_CACHE;
my @PEEK_CACHE_ORDER;

# Pure-Perl ISO BMFF / MP4 stream inspector for fast stereo classification and bad-esds detection.
# Walks top-level boxes via seek (skipping mdat) and inspects moov -> trak -> mdia -> minf -> stbl -> stsd.
# Returns hashref { stereo_native => 0|1, skip_native => 0|1 } or undef on any parse uncertainty.
sub peek_info {
	my $path = (@_ >= 2) ? $_[1] : $_[0];
	return undef unless defined $path;

	my @st = stat($path);
	return undef unless @st && -f _;
	my ($file_size, $fmtime) = ($st[7] || 0, $st[9] || 0);
	return undef if $file_size < 16;

	my $cache_key = "$path|$file_size|$fmtime";
	if (exists $PEEK_CACHE{$cache_key}) {
		return $PEEK_CACHE{$cache_key};
	}

	open my $fh, '<:raw', $path or return undef;

	my $moov = _find_box($fh, 0, $file_size, 'moov');
	if (!$moov) {
		close $fh;
		return undef;
	}

	my ($audio_tracks, $all_stereo_native, $skip_native) = (0, 1, 0);
	my $pos   = $moov->{data_start};
	my $end   = $moov->{end};
	my $guard = 0;

	while ($pos + 8 <= $end && ++$guard <= 512) {
		my $box = _read_box_header($fh, $pos, $end) or last;
		if ($box->{type} eq 'trak') {
			my $mdia = _find_box($fh, $box->{data_start}, $box->{end}, 'mdia');
			if ($mdia) {
				my $is_audio = 1;
				my $hdlr = _find_box($fh, $mdia->{data_start}, $mdia->{end}, 'hdlr');
				if ($hdlr && ($hdlr->{end} - $hdlr->{data_start}) >= 12) {
					seek($fh, $hdlr->{data_start} + 8, SEEK_SET);
					my $htype;
					if (read($fh, $htype, 4) == 4 && $htype ne 'soun') {
						$is_audio = 0;
					}
				}
				if ($is_audio) {
					$audio_tracks++;
					my $tinfo = _inspect_audio_mdia($fh, $mdia->{data_start}, $mdia->{end});
					if (!$tinfo) {
						$all_stereo_native = 0;
					} else {
						$all_stereo_native = 0 unless $tinfo->{stereo_native};
						$skip_native       = 1 if $tinfo->{skip_native};
					}
				}
			}
		}
		last if $box->{end} <= $pos;
		$pos = $box->{end};
	}

	close $fh;
	return undef unless $audio_tracks >= 1;

	# Only bypass ffprobe when there is a single audio track proven to be 1- or 2-channel standard AAC/ALAC/MP3
	my $stereo_native = ($audio_tracks == 1 && $all_stereo_native && !$skip_native) ? 1 : 0;
	my $info = {
		stereo_native => $stereo_native,
		skip_native   => $skip_native,
	};

	if (@PEEK_CACHE_ORDER >= 16) {
		my $evict = shift @PEEK_CACHE_ORDER;
		delete $PEEK_CACHE{$evict};
	}
	$PEEK_CACHE{$cache_key} = $info;
	push @PEEK_CACHE_ORDER, $cache_key;

	return $info;
}

# Parse MP4/M4A metadata atoms (moov/udta/meta/ilst and moov/meta/ilst) and optional cover art.
# Options: { with_cover => 0|1, cover_only => 0|1, file_size => $bytes }
sub parse {
	my ($class, $path, $opts) = @_;
	$opts ||= {};
	return undef unless defined $path;

	my $file_size = $opts->{file_size};
	if (!defined $file_size) {
		return undef unless -f $path;
		$file_size = -s _;
	}
	return undef unless $file_size && $file_size > 16;

	open my $fh, '<:raw', $path or return undef;

	my $moov = _find_box($fh, 0, $file_size, 'moov');
	if (!$moov) {
		close $fh;
		return undef;
	}

	my $cover_only = $opts->{cover_only} ? 1 : 0;
	my $with_cover = ($opts->{with_cover} || $cover_only) ? 1 : 0;

	my $state = {
		tags       => {},
		raw_tags   => {},
		has_cover  => 0,
		cover_len  => 0,
		cover_art  => undef,
		with_cover => $with_cover,
		cover_only => $cover_only,
	};

	# Single pass over moov children to locate 'udta' and direct 'meta' boxes without redundant scans
	my @meta_boxes;
	my $mpos   = $moov->{data_start};
	my $mend   = $moov->{end};
	my $mguard = 0;
	while ($mpos + 8 <= $mend && ++$mguard <= 512) {
		my $box = _read_box_header($fh, $mpos, $mend) or last;
		if ($box->{type} eq 'udta') {
			my $udta_meta = _find_box($fh, $box->{data_start}, $box->{end}, 'meta');
			push @meta_boxes, $udta_meta if $udta_meta;
		} elsif ($box->{type} eq 'meta') {
			push @meta_boxes, $box;
		}
		last if $box->{end} <= $mpos;
		$mpos = $box->{end};
	}

	for my $meta (@meta_boxes) {
		_parse_meta_box($fh, $meta, $state);
		last if $cover_only && defined $state->{cover_art};
	}

	close $fh;

	if ($cover_only) {
		return {
			has_cover => $state->{has_cover} ? 1 : 0,
			cover_len => $state->{cover_len} || 0,
			cover_art => $state->{cover_art},
		};
	}

	return {
		tags      => $state->{tags},
		raw_tags  => $state->{raw_tags},
		has_cover => $state->{has_cover} ? 1 : 0,
		cover_len => $state->{cover_len} || 0,
		cover_art => $state->{cover_art},
	};
}

# Convenience helper to extract raw embedded 'covr' image bytes via the cover_only fast path
sub extract_cover {
	my ($class, $path) = @_;
	my $meta = $class->parse($path, { with_cover => 1, cover_only => 1 });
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
		# Guard against 64-bit largesize exceeding addressable offset / 32-bit Perl IV precision
		return undef if $hi > 0x001FFFFF;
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

sub _find_child_box {
	my ($fh, $start, $end, $target) = @_;
	return undef if $start + 8 > $end;
	my $box = _find_box($fh, $start, $end, $target);
	return $box if $box;
	# Legacy QuickTime wraps esds/alac inside a 'wave' atom
	my $wave = _find_box($fh, $start, $end, 'wave');
	return _find_box($fh, $wave->{data_start}, $wave->{end}, $target) if $wave;
	return undef;
}

sub _inspect_audio_mdia {
	my ($fh, $mdia_start, $mdia_end) = @_;
	my $minf = _find_box($fh, $mdia_start, $mdia_end, 'minf') or return undef;
	my $stbl = _find_box($fh, $minf->{data_start}, $minf->{end}, 'stbl') or return undef;
	my $stsd = _find_box($fh, $stbl->{data_start}, $stbl->{end}, 'stsd') or return undef;

	return undef if ($stsd->{end} - $stsd->{data_start}) < 8;
	seek($fh, $stsd->{data_start}, SEEK_SET) or return undef;
	my $stsd_hdr;
	return undef unless read($fh, $stsd_hdr, 8) == 8;
	my (undef, $entry_count) = unpack('N2', $stsd_hdr);
	return undef unless $entry_count >= 1;

	my $pos     = $stsd->{data_start} + 8;
	my $entry   = _read_box_header($fh, $pos, $stsd->{end}) or return undef;
	my $fourcc  = $entry->{type};
	my $body_len = $entry->{end} - $entry->{data_start};
	return undef if $body_len < 28;

	seek($fh, $entry->{data_start}, SEEK_SET) or return undef;
	my $ase;
	return undef unless read($fh, $ase, 28) == 28;
	my ($version, $stsd_ch) = unpack('x8 n x6 n', $ase);

	my $child_off = 28;
	if ($version == 1) {
		$child_off = 44;
	} elsif ($version != 0) {
		# QuickTime AudioSampleEntry v2 is uncommon; fall back to ffprobe
		return undef;
	}
	my $child_start = $entry->{data_start} + $child_off;
	my $child_end   = $entry->{end};

	# Multi-entry stsd cannot be assumed simple stereo
	my $single_entry = ($entry_count == 1) ? 1 : 0;

	if ($fourcc eq 'alac') {
		my $alac_box = _find_child_box($fh, $child_start, $child_end, 'alac');
		return undef unless $alac_box;
		my $alac_len = $alac_box->{end} - $alac_box->{data_start};
		# Standard ISOBMFF alac FullBox = 4-byte version/flags + 24-byte ALACSpecificConfig (28 bytes; channels at +13).
		# Legacy raw ALACSpecificConfig without version/flags = 24 bytes (channels at +9). Anything else falls back to ffprobe.
		my $ch_off = ($alac_len == 28) ? 13 : ($alac_len == 24) ? 9 : undef;
		return undef unless defined $ch_off;
		seek($fh, $alac_box->{data_start} + $ch_off, SEEK_SET) or return undef;
		my $ch_byte;
		return undef unless read($fh, $ch_byte, 1) == 1;
		my $alac_ch   = unpack('C', $ch_byte);
		my $is_stereo = ($single_entry && $alac_ch >= 1 && $alac_ch <= 2) ? 1 : 0;
		return { stereo_native => $is_stereo, skip_native => 0 };
	}

	if ($fourcc eq 'mp4a') {
		my $esds_box = _find_child_box($fh, $child_start, $child_end, 'esds');
		return undef unless $esds_box;
		my $esds_len = $esds_box->{end} - $esds_box->{data_start};
		return undef if $esds_len < 8 || $esds_len > 65536;
		seek($fh, $esds_box->{data_start}, SEEK_SET) or return undef;
		my $esds_buf;
		return undef unless read($fh, $esds_buf, $esds_len) == $esds_len;

		my $esds = _parse_esds($esds_buf);
		return undef unless $esds && defined $esds->{oti};

		my $oti = $esds->{oti};
		# Standard MPEG-4 / MPEG-2 AAC
		if ($oti == 0x40 || $oti == 0x66 || $oti == 0x67 || $oti == 0x68) {
			my $aac_ch    = _parse_aac_asc_channels($esds->{asc});
			my $is_stereo = ($single_entry && defined $aac_ch && $aac_ch >= 1 && $aac_ch <= 2) ? 1 : 0;
			return { stereo_native => $is_stereo, skip_native => 0 };
		}
		# Standard MPEG-1 / MPEG-2 Audio (MP3/MP2) in MP4
		if ($oti == 0x69 || $oti == 0x6B) {
			my $is_stereo = ($single_entry && $stsd_ch >= 1 && $stsd_ch <= 2) ? 1 : 0;
			return { stereo_native => $is_stereo, skip_native => 0 };
		}

		# Non-AAC/MP3 objectTypeIndication inside mp4a (e.g. 0xA9 DTS, 0xA5 AC-3, 0xA6 E-AC-3, 0xAE AC-4):
		# Audio::Scan always aborts with "Invalid MP4 file (bad esds box)" and returns undef.
		return { stereo_native => 0, skip_native => 1 };
	}

	# Any other FourCC (ec-3, ac-3, mlpa, dtsh, dtsc, dtsl, dtse, Opus, fLaC, etc.):
	# Must probe via ffprobe, and keep native getTag enabled so Audio::Scan artwork/tags remain available.
	return { stereo_native => 0, skip_native => 0 };
}

sub _read_descr_len {
	my ($buf, $off_ref) = @_;
	my $len  = 0;
	my $blen = length($buf);
	for (1 .. 4) {
		return undef if $$off_ref >= $blen;
		my $b = unpack('C', substr($buf, $$off_ref++, 1));
		$len = ($len << 7) | ($b & 0x7F);
		last unless ($b & 0x80);
	}
	return $len;
}

sub _parse_esds {
	my ($buf) = @_;
	my $blen = length($buf);
	return undef if $blen < 8;
	my $off = 4; # skip FullBox version/flags

	my ($oti, $asc);
	while ($off < $blen) {
		my $tag  = unpack('C', substr($buf, $off++, 1));
		my $dlen = _read_descr_len($buf, \$off);
		return undef unless defined $dlen;
		my $dend = $off + $dlen;
		$dend = $blen if $dend > $blen;

		if ($tag == 0x03) {
			# ES_DescrTag: 2-byte ES_ID + 1-byte flags
			return undef if $off + 3 > $dend;
			my $flags = unpack('C', substr($buf, $off + 2, 1));
			$off += 3;
			$off += 2 if ($flags & 0x80);
			if ($flags & 0x40) {
				return undef if $off >= $dend;
				my $ulen = unpack('C', substr($buf, $off++, 1));
				$off += $ulen;
			}
			$off += 2 if ($flags & 0x20);
			next;
		} elsif ($tag == 0x04) {
			# DecoderConfigDescrTag: 1-byte objectTypeIndication + 12 bytes fixed fields
			return undef if $off + 13 > $dend;
			$oti = unpack('C', substr($buf, $off, 1));
			$off += 13;
			next;
		} elsif ($tag == 0x05) {
			# DecSpecificInfoTag (AudioSpecificConfig)
			$asc = substr($buf, $off, $dend - $off);
			last;
		} else {
			$off = $dend;
		}
	}

	return defined $oti ? { oti => $oti, asc => $asc } : undef;
}

sub _parse_aac_asc_channels {
	my ($asc) = @_;
	return undef unless defined $asc && length($asc) >= 2;

	my $bits = unpack('B*', substr($asc, 0, length($asc) > 8 ? 8 : length($asc)));
	my $pos  = 0;
	my $blen = length($bits);
	return undef if $blen < 13;

	my $aot = oct('0b' . substr($bits, $pos, 5));
	$pos += 5;
	if ($aot == 31) {
		return undef if $pos + 6 > $blen;
		$pos += 6;
	}

	return undef if $pos + 4 > $blen;
	my $sr_idx = oct('0b' . substr($bits, $pos, 4));
	$pos += 4;
	if ($sr_idx == 15) {
		return undef if $pos + 24 > $blen;
		$pos += 24;
	}

	return undef if $pos + 4 > $blen;
	my $ch_cfg = oct('0b' . substr($bits, $pos, 4));
	# channelConfiguration 0 means channel layout is in a Program Config Element (fall back to ffprobe)
	return ($ch_cfg >= 1 && $ch_cfg <= 7) ? $ch_cfg : undef;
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
	my $atom = $item->{type};

	# In cover_only mode, skip non-'covr' ilst items completely
	return if $state->{cover_only} && $atom ne 'covr';

	my $pos   = $item->{data_start};
	my $end   = $item->{end};
	my $guard = 0;

	my ($mean, $name);
	my @datas;

	# For small non-'covr' ilst items (<= 256 KB), read the entire item payload in a single read()
	# to avoid repeated seek() syscalls across child 'mean'/'name'/'data' boxes.
	my $item_len = $end - $pos;
	if ($atom ne 'covr' && $item_len > 0 && $item_len <= 256 * 1024) {
		seek($fh, $pos, SEEK_SET) or return;
		my $ibuf;
		return unless read($fh, $ibuf, $item_len) == $item_len;

		my $ioff = 0;
		while ($ioff + 8 <= $item_len && ++$guard <= 128) {
			my ($shdr_len, $stype, $s_dstart, $s_end) = _buf_read_box_header(\$ibuf, $ioff, $item_len) or last;
			my $slen = $s_end - $s_dstart;
			if ($stype eq 'mean' && $slen >= 4 && $slen <= 4096) {
				$mean = _decode_utf8(substr($ibuf, $s_dstart + 4, $slen - 4));
			} elsif ($stype eq 'name' && $slen >= 4 && $slen <= 4096) {
				$name = _decode_utf8(substr($ibuf, $s_dstart + 4, $slen - 4));
			} elsif ($stype eq 'data' && $slen >= 8 && $slen <= 256 * 1024) {
				my $dtype = unpack('N', substr($ibuf, $s_dstart, 4)) & 0x00FFFFFF;
				my $val   = ($slen > 8) ? substr($ibuf, $s_dstart + 8, $slen - 8) : '';
				push @datas, { type => $dtype, value => $val };
			}
			last if $s_end <= $ioff;
			$ioff = $s_end;
		}
	} else {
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
				my $max_len = ($atom eq 'covr') ? (32 * 1024 * 1024) : (256 * 1024);
				if ($atom eq 'covr' && !$state->{with_cover}) {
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
		my $canon   = $FREEFORM_MAP{$lc_name} // uc($name);
		for my $d (@datas) {
			my $decoded = _decode_data_value($d->{type}, $d->{value});
			next unless defined $decoded && length $decoded;
			_add_tag($state->{raw_tags}, $raw_key, $decoded);
			_add_tag($state->{tags}, $canon, $decoded);
		}
		return;
	}

	# Track number / total ('trkn') — supports 6/8-byte packed pairs and 4-byte track-only payloads
	if ($atom eq 'trkn') {
		for my $d (@datas) {
			my $val = $d->{value};
			my ($num, $tot);
			if (length($val) >= 6) {
				($num, $tot) = unpack('x2 n n', $val);
			} elsif (length($val) >= 4) {
				($num) = unpack('x2 n', $val);
			}
			if ($num && $num > 0) {
				my $raw = ($tot && $tot > 0) ? "$num/$tot" : "$num";
				_add_tag($state->{raw_tags}, 'TRKN', $raw);
				_add_tag($state->{tags}, 'TRACKNUM', $num);
				_add_tag($state->{tags}, 'TRACKTOTAL', $tot) if $tot && $tot > 0;
			}
		}
		return;
	}

	# Disc number / total ('disk') — supports 6/8-byte packed pairs and 4-byte disc-only payloads
	if ($atom eq 'disk') {
		for my $d (@datas) {
			my $val = $d->{value};
			my ($num, $tot);
			if (length($val) >= 6) {
				($num, $tot) = unpack('x2 n n', $val);
			} elsif (length($val) >= 4) {
				($num) = unpack('x2 n', $val);
			}
			if ($num && $num > 0) {
				my $raw = ($tot && $tot > 0) ? "$num/$tot" : "$num";
				_add_tag($state->{raw_tags}, 'DISK', $raw);
				_add_tag($state->{tags}, 'DISC', $num);
				_add_tag($state->{tags}, 'DISCC', $tot) if $tot && $tot > 0;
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

sub _buf_read_box_header {
	my ($buf_ref, $pos, $limit) = @_;
	return undef if $pos + 8 > $limit;
	my ($size, $type) = unpack('N a4', substr($$buf_ref, $pos, 8));
	my $hdr_len = 8;

	if ($size == 1) {
		return undef if $pos + 16 > $limit;
		my ($hi, $lo) = unpack('N2', substr($$buf_ref, $pos + 8, 8));
		return undef if $hi > 0x001FFFFF;
		$size    = ($hi * 4294967296) + $lo;
		$hdr_len = 16;
	} elsif ($size == 0) {
		$size = $limit - $pos;
	}

	return undef if $size < $hdr_len;
	my $end = $pos + $size;
	return undef if $end > $limit;

	return ($hdr_len, $type, $pos + $hdr_len, $end);
}

sub _decode_utf8 {
	my ($bytes) = @_;
	return '' unless defined $bytes;
	$bytes =~ s/\x00+$//;
	utf8::decode($bytes);
	$bytes =~ s/^\x{FEFF}//;
	return $bytes;
}

sub _decode_data_value {
	my ($dtype, $val) = @_;
	return undef unless defined $val;

	# 1 = UTF-8 text
	if ($dtype == 1) {
		return _decode_utf8($val);
	}
	# 2 = UTF-16 text (honors leading BOM if present, defaults to UTF-16BE per MP4 spec)
	if ($dtype == 2) {
		return '' unless length($val);
		my $enc = 'UTF-16BE';
		if (length($val) >= 2) {
			my $bom = substr($val, 0, 2);
			$enc = 'UTF-16LE' if $bom eq "\xFF\xFE";
		}
		my $s = eval { Encode::decode($enc, $val) };
		return undef unless defined $s;
		$s =~ s/\x00+$//;
		$s =~ s/^\x{FEFF}//;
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
