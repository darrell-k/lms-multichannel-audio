package Plugins::MultichannelAudio::Format::Wrapper;

use strict;
use warnings;

use Slim::Formats;
use base qw(Slim::Formats);

use JSON::XS ();
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;

use Plugins::MultichannelAudio::Format::Matroska;
use Plugins::MultichannelAudio::Format::MP4;

our $AUTOLOAD;

my $log   = logger('plugin.multichannelaudio');
my $prefs = preferences('plugin.multichannelaudio');

my %CANDIDATE_EXT_TO_NATIVE = (
	flac  => 'flc',
	flc   => 'flc',
	m4a   => 'mp4',
	mp4   => 'mp4',
	opus  => 'ops',
	ops   => 'ops',
	ogg   => 'ogg',
	oga   => 'ogg',
	wav   => 'wav',
	wv    => 'wvp',
	wvp   => 'wvp',
);

# Single-entry stat-keyed scan cache ("path|size|mtime") to avoid duplicate probes for the same file
my ($cached_probe_key, $cached_probe);

sub _ensureNativeLoaded {
	my ($native) = @_;
	return undef unless $native;
	if (!$Slim::Formats::loadedTagClasses{$native}) {
		eval "use $native";
		return undef if $@;
		$Slim::Formats::loadedTagClasses{$native} = 1;
	}
	return $native;
}

sub AUTOLOAD {
	my $method = $AUTOLOAD;
	$method =~ s/.*:://;
	return if $method eq 'DESTROY';

	my $native = _ensureNativeLoaded(_fallbackNativeClass());
	if ($native && $native->can($method)) {
		shift @_;
		return $native->$method(@_);
	}
	return undef;
}

sub can {
	my ($class, $method) = @_;
	my $code = $class->SUPER::can($method);
	return $code if $code;

	my $native = _ensureNativeLoaded(_fallbackNativeClass());
	return $native->can($method) if $native;
	return undef;
}

sub _fallbackNativeClass {
	return Plugins::MultichannelAudio::Plugin::originalFormatClass('flc')
		|| Plugins::MultichannelAudio::Plugin::originalFormatClass('mp4');
}

sub getInitialAudioBlock {
	my ($class, $fh, $url) = @_;
	my $path = _urlToPath($url);
	my $native = _ensureNativeLoaded(_nativeClassForPath($path) || _fallbackNativeClass());
	if ($native && $native->can('getInitialAudioBlock')) {
		return $native->getInitialAudioBlock($fh, $url);
	}
	return 0;
}

sub findFrameBoundaries {
	my ($class, $fh, $offset, $time) = @_;
	my $native = _ensureNativeLoaded(_fallbackNativeClass());
	if ($native && $native->can('findFrameBoundaries')) {
		return $native->findFrameBoundaries($fh, $offset, $time);
	}
	return undef;
}

sub canSeek {
	return 0;
}

sub _extractMkaCoverArt {
	my ($path) = @_;
	return undef unless defined $path && -f $path;

	my $meta = eval { Plugins::MultichannelAudio::Format::Matroska->parse($path, { with_cover => 1, cover_only => 1 }) };
	if ($meta) {
		return $meta->{cover_art} if defined $meta->{cover_art} && length($meta->{cover_art}) > 0;
		return undef unless $meta->{has_video_cover};
	}

	# Fallback when cover art is stored as a video stream (track_type == 1) or EBML header parse failed
	my $ffprobe = $prefs->get('ffprobe_path') || 'ffprobe';
	my $ffmpeg  = $ffprobe;
	$ffmpeg =~ s/ffprobe(\.exe)?$/ffmpeg$1/i;
	$ffmpeg = 'ffmpeg' if $ffmpeg eq $ffprobe;
	my $bin = Slim::Utils::Misc::findbin($ffmpeg) || $ffmpeg;

	open my $pipe, '-|', $bin, '-v', 'quiet', '-i', $path, '-map', '0:v:0', '-frames:v', '1', '-c:v', 'copy', '-f', 'image2pipe', '-'
		or return undef;
	binmode $pipe;
	local $/;
	my $data = <$pipe>;
	close $pipe;

	return (defined $data && length($data) > 0) ? $data : undef;
}

sub _extractMp4CoverArt {
	my ($path) = @_;
	return undef unless defined $path && -f $path;

	my $art = eval { Plugins::MultichannelAudio::Format::MP4->extract_cover($path) };
	return (defined $art && length($art) > 0) ? $art : undef;
}

sub getCoverArt {
	my ($class, $url) = @_;
	my $path = _urlToPath($url);
	if (defined $path) {
		$path =~ s/#[^#]+$//;
		if ($path =~ /\.mka$/i) {
			return _extractMkaCoverArt($path);
		}
		if ($path =~ /\.(?:m4a|mp4)$/i) {
			my $mp4_info = _peekMp4Info($path);
			if ($mp4_info && $mp4_info->{skip_native}) {
				return _extractMp4CoverArt($path);
			}
			my $native = _ensureNativeLoaded(_nativeClassForPath($path) || _fallbackNativeClass());
			if ($native && $native->can('getCoverArt')) {
				my $art = eval { $native->getCoverArt($url) };
				return $art if defined $art && length($art) > 0;
			}
			return _extractMp4CoverArt($path);
		}
	}
	my $native = _ensureNativeLoaded(_nativeClassForPath($path) || _fallbackNativeClass());
	if ($native && $native->can('getCoverArt')) {
		return $native->getCoverArt($url);
	}
	return undef;
}

sub getTag {
	my ($class, $url, $anchor) = @_;
	if (!defined $anchor && defined $url && $url =~ /#([^#]+)$/) {
		$anchor = $1;
	}
	my $path = _urlToPath($url);

	if (!$path || !-f $path) {
		my $native = _ensureNativeLoaded(_nativeClassForPath($path));
		return $native ? $native->getTag($url, $anchor) : undef;
	}

	# Fast path for 1- and 2-channel native FLAC files: inspect 26-byte STREAMINFO without spawning ffprobe
	if ($path =~ /\.flac$/i) {
		my $flac_ch = _peekFlacChannels($path);
		if (defined $flac_ch && $flac_ch <= 2) {
			my $native = _ensureNativeLoaded(_nativeClassForPath($path));
			return $native ? $native->getTag($url, $anchor) : undef;
		}
	}

	# Fast path for 1- and 2-channel standard MP4/M4A files (AAC/ALAC/MP3) without spawning ffprobe,
	# and detection of mp4a containers with non-AAC/MP3 esds (e.g. mp4a-A9 DTS) that abort Audio::Scan.
	my $mp4_info;
	if ($path =~ /\.(?:m4a|mp4)$/i) {
		$mp4_info = _peekMp4Info($path);
		if ($mp4_info && $mp4_info->{stereo_native}) {
			my $native = _ensureNativeLoaded(_nativeClassForPath($path));
			return $native ? $native->getTag($url, $anchor) : undef;
		}
	}

	my $probe = _probeFile($path);
	if (!$probe) {
		my $native = _ensureNativeLoaded(_nativeClassForPath($path));
		return $native ? $native->getTag($url, $anchor) : undef;
	}

	my $channels = $probe->{channels} || 2;
	my $vtype    = $probe->{virtual_type};
	my $is_mka   = ($path =~ /\.mka$/i) ? 1 : 0;

	# Matroska (.mka) container handling (single-track or multi-chapter album)
	if ($is_mka) {
		my $eff_type  = $vtype || 'mka';
		my $chapters  = $probe->{chapters} || [];
		my $cover_len = $probe->{cover_len} || 0;
		if (!$cover_len && $probe->{has_cover}) {
			my $art = _extractMkaCoverArt($path);
			$cover_len = length($art) if defined $art;
		}

		my $use_mka_proto = ($eff_type eq 'ec3' || $eff_type eq 'thd' || $eff_type eq 'dtshd'
			|| ($eff_type eq 'mchflc' && ($probe->{codec_id} || '') eq 'A_FLAC')
			|| $eff_type eq 'mka') ? 1 : 0;

		# Multi-chapter .mka album container
		if (scalar(@$chapters) > 1) {
			# Direct anchor lookup if requested for a single chapter fragment
			if (defined $anchor) {
				my ($ch, $idx) = Plugins::MultichannelAudio::Format::Matroska->find_chapter_for_anchor($chapters, $anchor);
				if ($ch) {
					my $cs    = ($ch->{start_time} // 0) + 0;
					my $ce    = ($ch->{end_time}   // 0) + 0;
					my $ctags = _buildTagsFromProbe($path, $probe, undef, $ch->{tags}, $idx + 1);
					$ctags->{CONTENT_TYPE} = $eff_type;
					$ctags->{CHANNELS}     = $channels;
					$ctags->{SECS}         = $ce - $cs;
					if ($cover_len) {
						$ctags->{COVER_LENGTH} = $cover_len;
						$ctags->{COVER}        = $cover_len;
					}
					_appendTitleBadge($ctags, $vtype, $probe->{badge});
					return wantarray ? ($ctags, $eff_type) : $ctags;
				}
			}

			my $file_url = ($url =~ m{^file://}i) ? $url : Slim::Utils::Misc::fileURLFromPath($path);
			$file_url =~ s/#[^#]+$//;
			my $mka_url = $file_url;
			$mka_url =~ s{^file://}{mka://}i;
			my $chap_base_url = $use_mka_proto ? $mka_url : $file_url;

			eval {
				Slim::Schema->search('Track', { url => { like => "$file_url#%" } })->delete_all;
				Slim::Schema->search('Track', { url => { like => "$mka_url#%" } })->delete_all;
			};

			my $created = 0;
			for my $idx (0 .. $#$chapters) {
				my $ch    = $chapters->[$idx];
				my $start = ($ch->{start_time} // 0) + 0;
				my $end   = ($ch->{end_time}   // 0) + 0;
				next unless $end > $start;

				my $dur      = $end - $start;
				my $chap_url = "${chap_base_url}#${start}-${end}";
				my $ctags    = _buildTagsFromProbe($path, $probe, undef, $ch->{tags}, $idx + 1);

				$ctags->{CONTENT_TYPE} = $eff_type;
				$ctags->{CHANNELS}     = $channels;
				$ctags->{SECS}         = $dur;
				$ctags->{AUDIO}        = 1;
				$ctags->{VIRTUAL}      = 1;
				if ($cover_len) {
					$ctags->{COVER_LENGTH} = $cover_len;
					$ctags->{COVER}        = $cover_len;
				}

				if ($probe->{cues} && @{ $probe->{cues} }) {
					my $c_start = Plugins::MultichannelAudio::Format::Matroska->find_cluster_offset_for_time($probe, $start);
					my $c_end   = Plugins::MultichannelAudio::Format::Matroska->find_cluster_offset_for_time($probe, $end);
					$c_end      = $probe->{seg_end} if !defined $c_end || $c_end <= $c_start;
					$ctags->{OFFSET} = int($c_start);
					$ctags->{SIZE}   = int($c_end - $c_start);
				} elsif ($probe->{secs} && $probe->{secs} > 0 && $probe->{size}) {
					my $byterate = $probe->{size} / $probe->{secs};
					$ctags->{OFFSET} = int($byterate * $start);
					$ctags->{SIZE}   = int($byterate * $dur);
				}

				_appendTitleBadge($ctags, $vtype, $probe->{badge});

				Slim::Formats::sanitizeTagValues($ctags, $path);
				Slim::Schema->updateOrCreate({
					url        => $chap_url,
					attributes => $ctags,
					readTags   => 0,
					commit     => 0,
				});
				$created++;
			}

			my $album_title = _firstScalar($probe->{tags}{ALBUM}) // _firstScalar($probe->{tags}{TITLE});
			if (!defined $album_title || !length $album_title) {
				($album_title) = ($path =~ m{([^/\\]+)$});
				$album_title =~ s/\.[^.]+$// if defined $album_title;
			}

			$log->info("Expanded multi-chapter MKA $path -> $created virtual tracks (type=$eff_type ch=$channels codec=$probe->{codec})");

			my $base_tags = {
				CONTENT_TYPE => 'cur',
				AUDIO        => 0,
				TITLE        => $album_title || $path,
			};
			return wantarray ? ($base_tags, 'cur') : $base_tags;
		}

		# Single-track .mka file (2ch stereo or multichannel/bitstream)
		my $tags = _buildTagsFromProbe($path, $probe, undef);
		$tags->{CONTENT_TYPE} = $eff_type;
		$tags->{CHANNELS}     = $channels;
		if ($cover_len) {
			$tags->{COVER_LENGTH} = $cover_len;
			$tags->{COVER}        = $cover_len;
		}

		_appendTitleBadge($tags, $vtype, $probe->{badge});

		# Route multichannel/bitstream single-track .mka through mka:// virtual track for direct Perl streaming
		# (restricting 'mchflc' to A_FLAC so non-FLAC multichannel .mka files use the file:// # FT ffmpeg rule)
		if ($vtype && $use_mka_proto && (!defined $url || $url !~ m{^mka://}i)) {
			my $file_url = ($url && $url =~ m{^file://}i) ? $url : Slim::Utils::Misc::fileURLFromPath($path);
			$file_url =~ s/#[^#]+$//;
			my $mka_url = $file_url;
			$mka_url =~ s{^file://}{mka://}i;

			eval {
				Slim::Schema->search('Track', { url => { like => "$file_url#%" } })->delete_all;
				Slim::Schema->search('Track', { url => { like => "$mka_url#%" } })->delete_all;
			};

			my $end_sec = ($probe->{secs} || 0) + 0;
			my $vurl    = "${mka_url}#0-${end_sec}";
			my %vtags   = %$tags;
			$vtags{AUDIO}   = 1;
			$vtags{VIRTUAL} = 1;
			if (defined $probe->{first_cluster} && defined $probe->{seg_end} && $probe->{seg_end} > $probe->{first_cluster}) {
				$vtags{OFFSET} = int($probe->{first_cluster});
				$vtags{SIZE}   = int($probe->{seg_end} - $probe->{first_cluster});
			}

			Slim::Formats::sanitizeTagValues(\%vtags, $path);
			Slim::Schema->updateOrCreate({
				url        => $vurl,
				attributes => \%vtags,
				readTags   => 0,
				commit     => 0,
			});

			$log->info("Classified MKA $path -> virtual mka:// track (type=$eff_type ch=$channels codec=$probe->{codec} profile=$probe->{profile})");

			my $base_tags = {
				CONTENT_TYPE => 'cur',
				AUDIO        => 0,
				TITLE        => _firstScalar($tags->{TITLE}) || $path,
			};
			return wantarray ? ($base_tags, 'cur') : $base_tags;
		}

		$log->info("Classified MKA $path -> type=$eff_type ch=$channels codec=$probe->{codec} profile=$probe->{profile}");
		return wantarray ? ($tags, $eff_type) : $tags;
	}

	# Strictly preserve 1- and 2-channel non-bitstream files untouched
	if (!$vtype && $channels <= 2) {
		my $native = _ensureNativeLoaded(_nativeClassForPath($path));
		if ($native) {
			return $native->getTag($url, $anchor);
		}
		return _buildTagsFromProbe($path, $probe, undef);
	}

	# Multichannel (>2 ch) or immersive bitstream (ec3, thd, dtshd)
	my $tags;
	if (!($mp4_info && $mp4_info->{skip_native})) {
		my $native = _ensureNativeLoaded(_nativeClassForPath($path));
		if ($native) {
			$tags = scalar eval { $native->getTag($url, $anchor) };
		}
	}

	$tags = _buildTagsFromProbe($path, $probe, $tags);
	$tags->{CONTENT_TYPE} = $vtype;
	$tags->{CHANNELS}     = $channels;
	if (!$tags->{COVER_LENGTH} && $probe->{cover_len}) {
		$tags->{COVER_LENGTH} = $probe->{cover_len};
		$tags->{COVER}        = $probe->{cover_len};
	}

	_appendTitleBadge($tags, $vtype, $probe->{badge});

	$log->info("Classified $path -> type=$vtype ch=$channels codec=$probe->{codec} profile=$probe->{profile}");

	return wantarray ? ($tags, $vtype) : $tags;
}

sub _urlToPath {
	my ($url) = @_;
	return undef unless defined $url;
	if ($url =~ m{^(?:file|mka)://}i) {
		my $furl = $url;
		$furl =~ s{^mka://}{file://}i;
		$furl =~ s/#[^#]+$//;
		return Slim::Utils::Misc::pathFromFileURL($furl);
	}
	return $url;
}

sub _nativeClassForPath {
	my ($path) = @_;
	return undef unless defined $path && $path =~ /\.([^.]+)$/;
	my $ext  = lc($1);
	my $type = $CANDIDATE_EXT_TO_NATIVE{$ext} or return undef;
	return Plugins::MultichannelAudio::Plugin::originalFormatClass($type);
}

sub _peekFlacChannels {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return undef;
	my $hdr;
	my $n = read($fh, $hdr, 26);
	close $fh;
	return undef unless defined $n && $n == 26;
	return undef unless substr($hdr, 0, 4) eq 'fLaC';

	# Block header (4 bytes): bit 7 = last-metadata-block flag, bits 0..6 = block type (0 = STREAMINFO)
	my $block_type = unpack('C', substr($hdr, 4, 1)) & 0x7f;
	return undef unless $block_type == 0;

	# STREAMINFO bytes 10..13 (offset 8 + 10 = 18 in file): 20 bits sample rate, 3 bits (channels - 1), 5 bits (bps - 1)
	my $packed = unpack('N', substr($hdr, 18, 4));
	my $channels = (($packed >> 9) & 0x07) + 1;
	return $channels;
}

# Delegate ISO BMFF / MP4 stereo fast-path & bad-esds inspection to shared Format::MP4->peek_info
sub _peekMp4Info {
	my ($path) = @_;
	return Plugins::MultichannelAudio::Format::MP4->peek_info($path);
}

sub _classifyStream {
	my ($codec, $profile, $channels, $tag_hashes_ref) = @_;
	if ($codec eq 'truehd' && $profile =~ /atmos/) {
		return ('thd', '[Atmos]');
	}
	if ($codec eq 'eac3' && $profile =~ /atmos/) {
		return ('ec3', '[Atmos]');
	}
	if ($codec eq 'eac3' && $channels > 2) {
		return ('ec3', '[E-AC-3]');
	}
	if ($codec eq 'dts' && $profile =~ /dts-hd ma/) {
		my @parts;
		if (ref $tag_hashes_ref eq 'ARRAY') {
			for my $th (@$tag_hashes_ref) {
				next unless ref $th eq 'HASH';
				for my $v (values %$th) {
					next unless defined $v;
					push @parts, (ref $v eq 'ARRAY' ? grep { defined $_ } @$v : $v);
				}
			}
		}
		my $hint  = join(' ', @parts);
		my $badge = ($hint =~ /auro[\s\-_]?3d/i) ? '[Auro-3D]' : '[DTS-HD MA]';
		return ('dtshd', $badge);
	}
	if ($channels > 2) {
		my $badge = ($channels == 6) ? '[5.1]' : ($channels == 8) ? '[7.1]' : "[${channels}ch]";
		return ('mchflc', $badge);
	}
	return (undef, undef);
}

sub _probeFile {
	my ($path) = @_;
	return undef unless defined $path;

	my @st = stat($path);
	return undef unless @st && -f _;
	my ($fsize, $fmtime) = ($st[7] || 0, $st[9] || 0);
	my $cache_key = "$path|$fsize|$fmtime";

	if (defined $cached_probe_key && $cached_probe_key eq $cache_key) {
		return $cached_probe;
	}

	if ($path =~ /\.mka$/i) {
		my $meta = eval { Plugins::MultichannelAudio::Format::Matroska->parse($path, { file_size => $fsize }) };
		if ($meta) {
			my $channels = int($meta->{channels} || 2);
			my $codec    = lc($meta->{codec} || '');
			my $profile  = lc($meta->{profile} || '');
			my $rate     = int($meta->{sample_rate} || 0);
			my $bps      = int($meta->{sample_size} || 0);

			my %merged_tags;
			if (ref $meta->{tags} eq 'HASH') {
				while (my ($k, $v) = each %{ $meta->{tags} }) {
					$merged_tags{ uc($k) } = $v if _hasTagValue($v);
				}
			}

			my ($vtype, $badge) = _classifyStream($codec, $profile, $channels, [\%merged_tags]);

			my $result = {
				channels       => $channels,
				codec          => $codec,
				codec_id       => $meta->{codec_id},
				profile        => $profile,
				sample_rate    => $rate,
				sample_size    => $bps,
				secs           => ($meta->{secs} || 0) + 0,
				bitrate        => int($meta->{bitrate} || 0),
				size           => int($meta->{size} || $fsize || 0),
				filesize       => $fsize,
				mtime          => $fmtime,
				tags           => \%merged_tags,
				chapters       => $meta->{chapters} || [],
				cues           => $meta->{cues} || [],
				first_cluster  => $meta->{first_cluster},
				seg_data_start => $meta->{seg_data_start},
				seg_end        => $meta->{seg_end},
				timecode_scale => $meta->{timecode_scale},
				track_number   => $meta->{track_number},
				has_cover      => $meta->{has_cover} ? 1 : 0,
				cover_len      => int($meta->{cover_len} || 0),
				virtual_type   => $vtype,
				badge          => $badge,
			};

			$cached_probe_key = $cache_key;
			$cached_probe     = $result;

			return $result;
		}
	}

	my $ffprobe = $prefs->get('ffprobe_path') || 'ffprobe';
	my $bin = Slim::Utils::Misc::findbin($ffprobe) || $ffprobe;

	open my $pipe, '-|', $bin, '-v', 'quiet', '-print_format', 'json', '-show_streams', '-show_format', '-show_chapters', $path
		or do {
			$log->warn("Failed to execute ffprobe ($bin) on $path: $!");
			return undef;
		};
	local $/;
	my $json_text = <$pipe>;
	close $pipe;

	return undef unless defined $json_text && length $json_text;

	my $data = eval { JSON::XS::decode_json($json_text) };
	if ($@ || ref $data ne 'HASH' || ref $data->{streams} ne 'ARRAY') {
		$log->warn("Invalid ffprobe JSON output for $path");
		return undef;
	}

	my ($audio_stream, $has_cover);
	for my $s (@{ $data->{streams} }) {
		my $stype = $s->{codec_type} || '';
		if (!$audio_stream && $stype eq 'audio') {
			$audio_stream = $s;
		} elsif (!$has_cover && $stype eq 'video') {
			my $disp   = ref $s->{disposition} eq 'HASH' ? $s->{disposition} : {};
			my $vcodec = lc($s->{codec_name} || '');
			if ($disp->{attached_pic} || $vcodec =~ /^(?:mjpeg|png|gif|bmp)$/) {
				$has_cover = 1;
			}
		}
	}
	return undef unless $audio_stream;

	my $channels = int($audio_stream->{channels} || 2);
	my $codec    = lc($audio_stream->{codec_name} || '');
	my $profile  = lc($audio_stream->{profile} || '');
	my $rate     = int($audio_stream->{sample_rate} || 0);
	my $bps      = int($audio_stream->{bits_per_raw_sample} || $audio_stream->{bits_per_sample} || 0);

	my %merged_tags;
	if (ref $data->{format}{tags} eq 'HASH') {
		while (my ($k, $v) = each %{ $data->{format}{tags} }) {
			$merged_tags{ uc($k) } = $v if defined $v && length $v;
		}
	}
	if (ref $audio_stream->{tags} eq 'HASH') {
		while (my ($k, $v) = each %{ $audio_stream->{tags} }) {
			$merged_tags{ uc($k) } //= $v if defined $v && length $v;
		}
	}

	# Supplement ffprobe tags with pure-Perl MP4 ilst atoms (e.g. WORK/©wrk, MOVEMENTNAME/©mvn,
	# multi-value tags, and covr byte length) so MP4/M4A files achieve full LMS-schema parity
	# even when Audio::Scan fails (e.g. mp4a-A9) or ffprobe omits standard iTunes atoms.
	my $cover_len = 0;
	if ($path =~ /\.(?:m4a|mp4)$/i) {
		my $mp4_meta = eval { Plugins::MultichannelAudio::Format::MP4->parse($path, { with_cover => 0, file_size => $fsize }) };
		if (ref $mp4_meta eq 'HASH') {
			if (ref $mp4_meta->{tags} eq 'HASH') {
				while (my ($k, $v) = each %{ $mp4_meta->{tags} }) {
					$merged_tags{ uc($k) } = $v if _hasTagValue($v);
				}
			}
			if ($mp4_meta->{has_cover}) {
				$has_cover = 1;
				$cover_len = $mp4_meta->{cover_len} || 0;
			}
		}
	}

	my ($vtype, $badge) = _classifyStream(
		$codec, $profile, $channels,
		[\%merged_tags, $data->{format}{tags}, $audio_stream->{tags}]
	);

	my $chapters = (ref $data->{chapters} eq 'ARRAY') ? $data->{chapters} : [];
	my $secs     = ($data->{format}{duration} || $audio_stream->{duration} || 0) + 0;
	my $bitrate  = int($audio_stream->{bit_rate} || $data->{format}{bit_rate} || 0);
	my $size     = int($data->{format}{size} || $fsize || 0);

	my $result = {
		channels     => $channels,
		codec        => $codec,
		profile      => $profile,
		sample_rate  => $rate,
		sample_size  => $bps,
		secs         => $secs,
		bitrate      => $bitrate,
		size         => $size,
		filesize     => $fsize,
		mtime        => $fmtime,
		tags         => \%merged_tags,
		chapters     => $chapters,
		has_cover    => $has_cover ? 1 : 0,
		cover_len    => $cover_len,
		virtual_type => $vtype,
		badge        => $badge,
	};

	$cached_probe_key = $cache_key;
	$cached_probe     = $result;

	return $result;
}

my %TAG_ALIASES = (
	'ALBUM_ARTIST'                 => 'ALBUMARTIST',
	'ALBUM ARTIST'                 => 'ALBUMARTIST',
	'MUSICBRAINZ_ALBUMARTIST'      => 'ALBUMARTIST',
	'MUSICBRAINZ ALBUM ARTIST'     => 'ALBUMARTIST',
	'MUSICBRAINZ_SORTNAME'         => 'ARTISTSORT',
	'MUSICBRAINZ SORTNAME'         => 'ARTISTSORT',
	'TITLE_SORT'                   => 'TITLESORT',
	'ALBUM_SORT'                   => 'ALBUMSORT',
	'ARTIST_SORT'                  => 'ARTISTSORT',
	'ALBUMARTIST_SORT'             => 'ALBUMARTISTSORT',
	'ALBUM_ARTIST_SORT'            => 'ALBUMARTISTSORT',
	'COMPOSER_SORT'                => 'COMPOSERSORT',
	'CONTENT_GROUP'                => 'GROUPING',
	'DESCRIPTION'                  => 'COMMENT',
	'SETSUBTITLE'                  => 'DISCSUBTITLE',
	'SET_PART_TITLE'               => 'DISCSUBTITLE',
	'DISC_SUBTITLE'                => 'DISCSUBTITLE',
	'UNSYNCEDLYRICS'               => 'LYRICS',
	'DISCTOTAL'                    => 'DISCC',
	'TOTALDISCS'                   => 'DISCC',
	'TOTAL_PARTS'                  => 'DISCC',
	'TOTALTRACKS'                  => 'TRACKTOTAL',
	'TOTAL_TRACKS'                 => 'TRACKTOTAL',
	'MOVEMENT_NAME'                => 'MOVEMENTNAME',
	'MOVEMENT_NUMBER'              => 'MOVEMENTNUM',
	'MOVEMENT_TOTAL'               => 'MOVEMENTTOTAL',
	'CATALOG_NUMBER'               => 'CATALOGNUMBER',
	'CATALOGUE_NUMBER'             => 'CATALOGNUMBER',
	'PUBLISHER'                    => 'LABEL',
	'ORGANIZATION'                 => 'LABEL',
	'RELEASE_TYPE'                 => 'RELEASETYPE',
	'MUSICBRAINZ_TRACKID'          => 'MUSICBRAINZ_ID',
	'MUSICBRAINZ TRACK ID'         => 'MUSICBRAINZ_ID',
	'MUSICBRAINZ_ALBUMID'          => 'MUSICBRAINZ_ALBUM_ID',
	'MUSICBRAINZ ALBUM ID'         => 'MUSICBRAINZ_ALBUM_ID',
	'MUSICBRAINZ_ARTISTID'         => 'MUSICBRAINZ_ARTIST_ID',
	'MUSICBRAINZ ARTIST ID'        => 'MUSICBRAINZ_ARTIST_ID',
	'MUSICBRAINZ_ALBUMARTISTID'    => 'MUSICBRAINZ_ALBUMARTIST_ID',
	'MUSICBRAINZ ALBUM ARTIST ID'  => 'MUSICBRAINZ_ALBUMARTIST_ID',
	'MUSICBRAINZ_RELEASEGROUPID'   => 'MUSICBRAINZ_RELEASEGROUP_ID',
	'MUSICBRAINZ RELEASE GROUP ID' => 'MUSICBRAINZ_RELEASEGROUP_ID',
	'MUSICBRAINZ_ALBUMSTATUS'      => 'MUSICBRAINZ_ALBUM_STATUS',
	'MUSICBRAINZ ALBUM STATUS'     => 'MUSICBRAINZ_ALBUM_STATUS',
	'MUSICBRAINZ_TRMID'            => 'MUSICBRAINZ_TRM_ID',
	'MUSICBRAINZ TRM ID'           => 'MUSICBRAINZ_TRM_ID',
	'MUSICBRAINZ_ALBUMTYPE'        => 'RELEASETYPE',
	'MUSICBRAINZ_ALBUM_TYPE'       => 'RELEASETYPE',
	'MUSICBRAINZ ALBUM TYPE'       => 'RELEASETYPE',
	'REPLAY GAIN'                  => 'REPLAYGAIN_TRACK_GAIN',
	'PEAK LEVEL'                   => 'REPLAYGAIN_TRACK_PEAK',
);

my %REPLAYGAIN_KEYS = map { $_ => 1 } (
	'REPLAYGAIN_TRACK_GAIN',
	'REPLAYGAIN_TRACK_PEAK',
	'REPLAYGAIN_ALBUM_GAIN',
	'REPLAYGAIN_ALBUM_PEAK',
	'REPLAYGAIN_REFERENCE_LOUDNESS',
	'REPLAY GAIN',
	'PEAK LEVEL',
	'MEDIA JUKEBOX: ALBUM GAIN',
	'MEDIA JUKEBOX: REPLAY GAIN',
	'MEDIA JUKEBOX: PEAK LEVEL',
	'ITUNNORM',
);

my %SKIP_PASSTHROUGH_KEYS = map { $_ => 1 } (
	keys(%TAG_ALIASES),
	qw(
		DISCNUMBER TRACK TRACKNUMBER PART_NUMBER TOTAL_PARTS
		DATE DATE_RECORDED DATE_RELEASED ORIGINAL_DATE ORIGINALDATE ORIGINALYEAR
		BPS DURATION NUMBER_OF_BYTES NUMBER_OF_FRAMES SOURCE_ID
		MAJOR_BRAND MINOR_VERSION COMPATIBLE_BRANDS ENCODER CREATION_TIME
		HANDLER_NAME LANGUAGE FILENAME MIMETYPE
		CONTENT_TYPE CHANNELS SAMPLERATE SAMPLESIZE SECS BITRATE SIZE
		FILESIZE TIMESTAMP OFFSET AUDIO VIRTUAL COVER COVER_LENGTH URL
	),
);

sub _isReplayGainKey {
	my ($k) = @_;
	return 0 unless defined $k;
	my $uc = uc($k);
	return 1 if $REPLAYGAIN_KEYS{$uc};
	return 1 if $uc =~ /^(?:REPLAYGAIN_|R128_|ITUNNORM$)/;
	return 0;
}

sub _hasTagValue {
	my ($v) = @_;
	return 0 unless defined $v;
	return scalar(@$v) > 0 if ref $v eq 'ARRAY';
	return length($v) > 0;
}

sub _firstScalar {
	my ($v) = @_;
	return undef unless defined $v;
	return $v->[0] if ref $v eq 'ARRAY';
	return $v;
}

sub _appendTitleBadge {
	my ($tags, $vtype, $badge) = @_;
	return unless $vtype && $badge && $prefs->get('append_title_tags');
	my $t = $tags->{TITLE};
	return unless _hasTagValue($t);
	if (ref $t eq 'ARRAY') {
		my @copy = @$t;
		if (defined $copy[0] && length($copy[0]) && $copy[0] !~ /\Q$badge\E/) {
			$copy[0] = "$copy[0] $badge";
			$tags->{TITLE} = \@copy;
		}
	} elsif ($t !~ /\Q$badge\E/) {
		$tags->{TITLE} = "$t $badge";
	}
}

sub _normalizeCompilationFlag {
	my ($href) = @_;
	return unless ref $href eq 'HASH' && exists $href->{COMPILATION};
	my $cv = _firstScalar($href->{COMPILATION});
	if (!defined $cv || $cv eq '') {
		delete $href->{COMPILATION};
	} elsif ($cv =~ /^(?:1|yes|true|y)$/i) {
		$href->{COMPILATION} = 1;
	} elsif ($cv =~ /^(?:0|no|false|n)$/i) {
		$href->{COMPILATION} = 0;
	}
}

sub _buildTagsFromProbe {
	my ($path, $probe, $base, $chap_tags, $chap_num) = @_;
	my %tags = ref $base eq 'HASH' ? %$base : ();
	my %pt   = %{ $probe->{tags} || {} };

	if (ref $chap_tags eq 'HASH') {
		# Container-level TITLE in multi-chapter MKA is the album title, not the track title
		delete $pt{TITLE};
		while (my ($k, $v) = each %$chap_tags) {
			$pt{ uc($k) } = $v if _hasTagValue($v);
		}
	}

	my $vtype = lc($probe->{virtual_type} || '');
	my $codec = lc($probe->{codec} || '');
	my $is_bitstream = (
		$vtype eq 'ec3' || $vtype eq 'thd' || $vtype eq 'dtshd'
		|| $codec eq 'truehd' || $codec eq 'eac3' || $codec eq 'ac3' || $codec =~ /^dts/
	) ? 1 : 0;

	# Normalize format/tagger aliases into Lyrion canonical keys in deterministic key order
	for my $alias (sort keys %TAG_ALIASES) {
		my $canon = $TAG_ALIASES{$alias};
		if (_hasTagValue($pt{$alias}) && !_hasTagValue($pt{$canon})) {
			$pt{$canon} = $pt{$alias};
		}
	}

	# Never pass ReplayGain / R128 / iTunNORM tags on bitstream formats (TrueHD, E-AC-3, AC-3, DTS)
	# to prevent any accidental gain scaling / white noise on AVR passthrough.
	if ($is_bitstream) {
		for my $k (keys %pt) {
			delete $pt{$k} if _isReplayGainKey($k);
		}
		for my $k (keys %tags) {
			delete $tags{$k} if _isReplayGainKey($k);
		}
	}

	_normalizeCompilationFlag(\%pt);
	_normalizeCompilationFlag(\%tags);

	# Disc number and disc count (supports "1/3" or separate DISC/DISCNUMBER + DISCC)
	if (!_hasTagValue($tags{DISC})) {
		my $dval = _firstScalar($pt{DISC} // $pt{DISCNUMBER});
		if (defined $dval && $dval =~ /^(\d+)\s*\/\s*(\d+)/) {
			$tags{DISC}  = int($1);
			$tags{DISCC} = int($2) if !_hasTagValue($tags{DISCC});
		} elsif (defined $dval && $dval =~ /^(\d+)/) {
			$tags{DISC} = int($1);
		}
	}
	if (!_hasTagValue($tags{DISCC})) {
		my $dc = _firstScalar($pt{DISCC});
		if (defined $dc && $dc =~ /^(\d+)/) {
			$tags{DISCC} = int($1);
		} else {
			my $dval = _firstScalar($pt{DISC} // $pt{DISCNUMBER});
			if (defined $dval && $dval =~ /^\d+\s*\/\s*(\d+)/) {
				$tags{DISCC} = int($1);
			}
		}
	}

	if (!_hasTagValue($tags{YEAR})) {
		for my $dkey (qw(YEAR DATE DATE_RECORDED DATE_RELEASED ORIGINAL_DATE ORIGINALDATE ORIGINALYEAR)) {
			my $dv = _firstScalar($pt{$dkey});
			if (defined $dv && $dv =~ /^(\d{4})/) {
				$tags{YEAR} = $1;
				last;
			}
		}
	}

	if (!_hasTagValue($tags{TRACKNUM})) {
		my $trk = _firstScalar($pt{TRACKNUM} // $pt{TRACK} // $pt{TRACKNUMBER} // $pt{PART_NUMBER});
		if (defined $trk && $trk =~ /^(\d+)\s*\/\s*(\d+)/) {
			$tags{TRACKNUM}   = int($1);
			$tags{TRACKTOTAL} = int($2) if !_hasTagValue($tags{TRACKTOTAL});
		} elsif (defined $trk && $trk =~ /^(\d+)/) {
			$tags{TRACKNUM} = int($1);
		} elsif (defined $chap_num) {
			$tags{TRACKNUM} = int($chap_num);
		}
	}
	if (!_hasTagValue($tags{TRACKTOTAL})) {
		my $tt = _firstScalar($pt{TRACKTOTAL});
		if (defined $tt && $tt =~ /^(\d+)/) {
			$tags{TRACKTOTAL} = int($1);
		} else {
			my $trk = _firstScalar($pt{TRACKNUM} // $pt{TRACK} // $pt{TRACKNUMBER} // $pt{PART_NUMBER});
			if (defined $trk && $trk =~ /^\d+\s*\/\s*(\d+)/) {
				$tags{TRACKTOTAL} = int($1);
			}
		}
	}

	# Copy canonical Lyrion metadata keys and pass through custom contributor roles
	while (my ($k, $v) = each %pt) {
		next unless _hasTagValue($v);
		next if $k =~ /^_/;
		next if $SKIP_PASSTHROUGH_KEYS{$k};
		next if $is_bitstream && _isReplayGainKey($k);
		next if $k eq 'DISC' || $k eq 'DISCC' || $k eq 'YEAR' || $k eq 'TRACKNUM' || $k eq 'TRACKTOTAL';
		$tags{$k} = $v if !_hasTagValue($tags{$k});
	}

	if (!_hasTagValue($tags{TITLE})) {
		if (defined $chap_num) {
			$tags{TITLE} = "Track $chap_num";
		} else {
			my ($name) = ($path =~ m{([^/\\]+)$});
			$name =~ s/\.[^.]+$// if defined $name;
			$tags{TITLE} = $name || $path;
		}
	}

	$tags{CHANNELS}   ||= $probe->{channels};
	$tags{SAMPLERATE} ||= $probe->{sample_rate} if $probe->{sample_rate};
	$tags{SAMPLESIZE} ||= $probe->{sample_size} || 24;
	$tags{SECS}       ||= $probe->{secs} if $probe->{secs};
	$tags{BITRATE}    ||= $probe->{bitrate} if $probe->{bitrate};
	$tags{SIZE}       ||= $probe->{size} if $probe->{size};
	if (defined $probe->{filesize} && defined $probe->{mtime}) {
		$tags{FILESIZE}  ||= $probe->{filesize};
		$tags{TIMESTAMP} ||= $probe->{mtime};
	} elsif (defined $path && -f $path) {
		my ($fsize, $fmtime) = (stat(_))[7, 9];
		$tags{FILESIZE}  ||= $fsize  if defined $fsize;
		$tags{TIMESTAMP} ||= $fmtime if defined $fmtime;
	}

	return \%tags;
}

1;
