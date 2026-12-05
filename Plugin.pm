package Plugins::MultichannelAudio::Plugin;

use strict;
use warnings;

use base qw(Slim::Plugin::Base);

use Scalar::Util qw(blessed);
use Slim::Formats;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::MultichannelAudio::Format::Wrapper;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.multichannelaudio',
	defaultLevel => 'INFO',
	description  => 'PLUGIN_MULTICHANNEL_AUDIO',
});

my $prefs = preferences('plugin.multichannelaudio');

my %SCAN_INTERCEPT_TYPES = map { $_ => 1 } qw(
	flc alc alcx mp4 mp4x ops ogg wav wv wvp wvpx mka ac3 dts mchflc ec3 thd dtshd
);

my %ALWAYS_INTERCEPT_TYPES = map { $_ => 1 } qw(
	wv mka ac3 dts mchflc ec3 thd dtshd
);

my %VIRTUAL_TYPES = map { $_ => 1 } qw(
	mchflc ec3 thd dtshd
);

my %BITSTREAM_FORMAT_BYTE = (
	ec3   => 'E',
	thd   => 'T',
	dtshd => 'H',
);

my %ORIG_FORMAT_CLASS;
my %PRIOR_TAG_CLASSES;
my %PRIOR_LOADED_TAG_CLASSES;
my %ADDED_TAG_CLASSES;
my $orig_classForFormat;
my $orig_getConvertCommand2;
my $orig_canDirectStream;
my $orig_stream_s;
my $orig_local_deleted;
my $orig_isValidRemoteHandler;
my $orig_pathFromFileURL;
my $orig_isFileURL;
my $orig_image_resize;
my $orig_tagDump;
my $orig_trackinfo_menu;

sub initPlugin {
	my $class = shift;

	$prefs->init({
		ffprobe_path      => 'ffprobe',
		append_title_tags => 0,
	});

	$class->SUPER::initPlugin(@_);

	if (defined(&main::WEBUI) && main::WEBUI()) {
		require Plugins::MultichannelAudio::Settings;
		Plugins::MultichannelAudio::Settings->new();
	}

	_installHooks();

	$log->info('Plugins::MultichannelAudio initialized (Lyrion Music Server 9.0+)');
}

sub shutdownPlugin {
	_removeHooks();
}

sub originalFormatClass {
	my ($type) = @_;
	return undef unless defined $type;
	my $lc = lc($type);
	if (!exists $ORIG_FORMAT_CLASS{$lc} && $orig_classForFormat) {
		$ORIG_FORMAT_CLASS{$lc} = $orig_classForFormat->('Slim::Formats', $lc);
	}
	return $ORIG_FORMAT_CLASS{$lc};
}

sub _isScanning {
	return 1 if defined(&main::SCANNER) && main::SCANNER();
	if (Slim::Music::Import->can('stillScanning')) {
		return 1 if eval { Slim::Music::Import->stillScanning() };
	}
	return 0;
}

sub _extractTrack {
	my ($obj) = @_;
	return undef unless defined $obj && blessed($obj);
	if ($obj->can('currentTrack')) {
		my $t = eval { $obj->currentTrack() };
		return $t if $t;
	}
	if ($obj->can('track')) {
		my $t = eval { $obj->track() };
		return $t if $t;
	}
	if ($obj->can('content_type')) {
		return $obj;
	}
	return undef;
}

sub _activeTrackForClient {
	my ($client, $params) = @_;
	if (ref $params eq 'HASH') {
		if ($params->{song}) {
			my $t = _extractTrack($params->{song});
			return $t if $t;
		}
		if ($params->{controller} && blessed($params->{controller})) {
			if ($params->{controller}->can('song')) {
				my $t = _extractTrack(eval { $params->{controller}->song() });
				return $t if $t;
			}
			my $t = _extractTrack($params->{controller});
			return $t if $t;
		}
	}
	return undef unless defined $client && blessed($client);
	if ($client->can('streamingSong')) {
		my $ssong = eval { $client->streamingSong() };
		my $t = _extractTrack($ssong);
		return $t if $t;
	}
	if ($client->can('playingSong')) {
		my $psong = eval { $client->playingSong() };
		my $t = _extractTrack($psong);
		return $t if $t;
	}
	return undef;
}

sub _installHooks {
	no warnings 'redefine';

	# Register virtual/custom types in Slim::Formats so loadTagFormatForType() succeeds during playback
	Slim::Formats->init();
	for my $vtype (keys %ALWAYS_INTERCEPT_TYPES) {
		if (!exists $PRIOR_TAG_CLASSES{$vtype} && !exists $ADDED_TAG_CLASSES{$vtype}) {
			if (exists $Slim::Formats::tagClasses{$vtype}) {
				$PRIOR_TAG_CLASSES{$vtype}        = $Slim::Formats::tagClasses{$vtype};
				$PRIOR_LOADED_TAG_CLASSES{$vtype} = $Slim::Formats::loadedTagClasses{$vtype};
			} else {
				$ADDED_TAG_CLASSES{$vtype} = 1;
			}
		}
		$Slim::Formats::tagClasses{$vtype}       = 'Plugins::MultichannelAudio::Format::Wrapper';
		$Slim::Formats::loadedTagClasses{$vtype} = 1;
	}

	# Register custom mka:// protocol handler for direct Perl EBML access-unit streaming
	require Slim::Player::ProtocolHandlers;
	require Plugins::MultichannelAudio::ProtocolHandler::ProtocolHandler_Matroska;
	Slim::Player::ProtocolHandlers->registerHandler(
		'mka',
		'Plugins::MultichannelAudio::ProtocolHandler::ProtocolHandler_Matroska'
	);

	# Mark mka:// as a local protocol in Slim::Music::Info::isRemoteURL so Slim::Schema
	# persists virtual chapter/bitstream tracks in the SQLite library instead of RemoteTrack.
	if (!$orig_isValidRemoteHandler) {
		my $coderef = Slim::Player::ProtocolHandlers->can('isValidRemoteHandler');
		if ($coderef) {
			$orig_isValidRemoteHandler = $coderef;
			*Slim::Player::ProtocolHandlers::isValidRemoteHandler = sub {
				my ($self, $protocol) = @_;
				return 0 if defined $protocol && lc($protocol) eq 'mka';
				return $orig_isValidRemoteHandler->(@_);
			};
		}
	}

	# Resolve mka:// URLs to local filesystem paths in Slim::Utils::Misc::pathFromFileURL
	# and Slim::Music::Info::isFileURL so Artwork, ImageResizer, and Track->path find
	# both embedded MKV cover art and standalone folder cover.jpg/folder.jpg images.
	if (!$orig_pathFromFileURL) {
		my $coderef = Slim::Utils::Misc->can('pathFromFileURL');
		if ($coderef) {
			$orig_pathFromFileURL = $coderef;
			*Slim::Utils::Misc::pathFromFileURL = sub {
				my ($url, @rest) = @_;
				if (defined $url && !ref $url && $url =~ m{^mka://}i) {
					$url =~ s{^mka://}{file://}i;
				}
				return $orig_pathFromFileURL->($url, @rest);
			};
		}
	}

	if (!$orig_isFileURL) {
		eval { require Slim::Music::Info };
		my $coderef = Slim::Music::Info->can('isFileURL');
		if ($coderef) {
			$orig_isFileURL = $coderef;
			*Slim::Music::Info::isFileURL = sub {
				my ($url, @rest) = @_;
				return 1 if defined $url && !ref $url && $url =~ m{^mka://}i;
				return $orig_isFileURL->($url, @rest);
			};
		}
	}

	# Intercept Slim::Utils::ImageResizer::resize for .mka files and Audio::Scan-incompatible
	# MP4/M4A files (e.g. mp4a-A9 DTS-HD MA) so both the scanner (precacheAllArtwork) and
	# live web UI (Slim::Web::Graphics) receive raw embedded cover art bytes.
	if (!$orig_image_resize) {
		eval { require Slim::Utils::ImageResizer };
		my $coderef = Slim::Utils::ImageResizer->can('resize');
		if ($coderef) {
			$orig_image_resize = $coderef;
			*Slim::Utils::ImageResizer::resize = sub {
				my ($class, $file, @rest) = @_;
				if (defined $file && !ref $file) {
					if ($file =~ /\.mka(?:#[^#]+)?$/i) {
						my $mka_path = $file;
						$mka_path =~ s/#[^#]+$//;
						my $art = Plugins::MultichannelAudio::Format::Wrapper::_extractMkaCoverArt($mka_path);
						if (defined $art && length($art) > 0) {
							return $orig_image_resize->($class, \$art, @rest);
						}
					} elsif ($file =~ /\.(?:m4a|mp4)(?:#[^#]+)?$/i) {
						my $mp4_path = $file;
						$mp4_path =~ s/#[^#]+$//;
						my $mp4_info = Plugins::MultichannelAudio::Format::Wrapper::_peekMp4Info($mp4_path);
						if ($mp4_info && $mp4_info->{skip_native}) {
							my $art = Plugins::MultichannelAudio::Format::Wrapper::_extractMp4CoverArt($mp4_path);
							if (defined $art && length($art) > 0) {
								return $orig_image_resize->($class, \$art, @rest);
							}
						}
					}
				}
				return $orig_image_resize->($class, $file, @rest);
			};
		}
	}

	# 1. Intercept Slim::Formats->classForFormat:
	#    - Always for new virtual/container types (mchflc, ec3, thd, dtshd, mka, wv, ac3, dts)
	#    - For native stereo types (flc, mp4, alc, etc.) ONLY while library scanning is active,
	#      leaving live stereo playback 100% untouched on native Slim::Formats::* classes.
	if (!$orig_classForFormat) {
		my $coderef = Slim::Formats->can('classForFormat');
		if ($coderef) {
			$orig_classForFormat = $coderef;
			*Slim::Formats::classForFormat = sub {
				my ($self, $type) = @_;
				my $orig = $orig_classForFormat->(@_);
				if (defined $type) {
					my $lc = lc($type);
					if ($ALWAYS_INTERCEPT_TYPES{$lc} || ($SCAN_INTERCEPT_TYPES{$lc} && _isScanning())) {
						if ($orig && !exists $ORIG_FORMAT_CLASS{$lc}) {
							$ORIG_FORMAT_CLASS{$lc} = $orig;
						}
						return 'Plugins::MultichannelAudio::Format::Wrapper';
					}
				}
				return $orig;
			};
		}
	}

	# Hook Slim::Utils::Scanner::Local::deleted so removing a multi-chapter .mka
	# base track ('cur') also purges its #start-end virtual chapter tracks.
	if (!$orig_local_deleted) {
		require Slim::Utils::Scanner::Local;
		my $coderef = Slim::Utils::Scanner::Local->can('deleted');
		if ($coderef) {
			$orig_local_deleted = $coderef;
			*Slim::Utils::Scanner::Local::deleted = sub {
				my ($url) = @_;
				if (defined $url && !ref $url && $url =~ /\.mka$/i) {
					my $dbh = eval { Slim::Schema->dbh };
					if ($dbh) {
						my $mka_url = $url;
						$mka_url =~ s{^file://}{mka://}i;
						my $sth = $dbh->prepare_cached(
							'SELECT url FROM tracks WHERE (url LIKE ? OR url LIKE ?) AND `virtual` = 1'
						);
						$sth->execute("$url#%", "$mka_url#%");
						my @vurls;
						while (my ($vurl) = $sth->fetchrow_array) {
							push @vurls, $vurl;
						}
						$sth->finish;
						for my $vurl (@vurls) {
							$orig_local_deleted->($vurl);
						}
					}
				}
				return $orig_local_deleted->(@_);
			};
		}
	}

	return if defined(&main::SCANNER) && main::SCANNER();

	require Slim::Player::Squeezebox;
	require Slim::Player::Squeezebox2;
	require Slim::Player::TranscodingHelper;

	# 2. Enforce sync-group capability intersection in TranscodingHelper::getConvertCommand2
	#    Signature: ($songOrTrack, $type, $streamModes, $need, $want, $formatOverride, $rateOverride)
	if (!$orig_getConvertCommand2) {
		my $coderef = Slim::Player::TranscodingHelper->can('getConvertCommand2');
		if ($coderef) {
			$orig_getConvertCommand2 = $coderef;
			*Slim::Player::TranscodingHelper::getConvertCommand2 = sub {
				my ($songOrTrack, $format, $streamModes, $need, $want, $formatOverride, $rateOverride) = @_;

				my $ctype = (defined $format && !ref $format) ? lc($format) : '';
				if (!$ctype || !$VIRTUAL_TYPES{$ctype}) {
					return $orig_getConvertCommand2->(@_);
				}

				my $track;
				my $client;
				if (blessed($songOrTrack)) {
					if ($songOrTrack->isa('Slim::Player::Song')) {
						$track  = eval { $songOrTrack->currentTrack() };
						$client = eval { $songOrTrack->master() };
					} elsif ($songOrTrack->isa('Slim::Player::Client')) {
						$client = $songOrTrack;
						$track  = _activeTrackForClient($client);
					} else {
						$track = _extractTrack($songOrTrack);
					}
				}

				my $channels = ($track && blessed($track) && $track->can('channels')) ? int($track->channels || 6) : 6;
				my $capable  = $client ? _syncGroupSupports($client, $ctype, $channels) : 0;

				my @args = @_;
				if ($track && blessed($track) && $track->can('url') && ($track->url || '') !~ m{^mka://}i) {
					if (ref $streamModes eq 'ARRAY') {
						$args[2] = [ grep { $_ ne 'I' } @$streamModes ];
					}
				}
				if ($capable) {
					# Force native bitstream or multichannel FLAC rule instead of stereo 'flc' fallback
					$args[5] ||= ($ctype eq 'mchflc') ? 'flc' : $ctype;
					return $orig_getConvertCommand2->(@args);
				}

				my $cname = ($client && blessed($client) && $client->can('name')) ? $client->name : 'unknown';
				$log->info("Downgrading $ctype (${channels}ch) to 2ch stereo FLAC fallback for $cname");

				$args[5] ||= 'flc';

				if ($ctype eq 'mchflc') {
					my $is_list = wantarray;
					my @res = $is_list ? $orig_getConvertCommand2->(@args) : (scalar $orig_getConvertCommand2->(@args));
					if (ref $res[0] eq 'HASH' && defined $res[0]->{command}) {
						$res[0]->{command} =~ s/-c:a\s+flac/-ac 2 -c:a flac/;
					}
					return $is_list ? @res : $res[0];
				}

				return $orig_getConvertCommand2->(@args);
			};
		}
	}

	# 3. Route virtual multichannel/bitstream formats through custom-convert.conf
	if (!$orig_canDirectStream) {
		my $coderef = Slim::Player::Squeezebox2->can('canDirectStream');
		if ($coderef) {
			$orig_canDirectStream = $coderef;
			*Slim::Player::Squeezebox2::canDirectStream = sub {
				my ($client, $url, $song) = @_;

				my $track = _extractTrack($song);
				if (!$track && defined $url && !ref $url) {
					$track = eval { Slim::Schema->objectForUrl({ url => $url }) };
				}
				my $ctype = ($track && blessed($track) && $track->can('content_type')) ? lc($track->content_type || '') : '';

				if ($ctype && $VIRTUAL_TYPES{$ctype}) {
					return 0;
				}

				return $orig_canDirectStream->(@_);
			};
		}
	}

	# 4. Patch SlimProto strm 's' header bytes (format, pcm_channels, replay_gain) in Squeezebox::sendFrame
	if (!$orig_stream_s) {
		my $coderef = Slim::Player::Squeezebox2->can('stream_s');
		if ($coderef) {
			$orig_stream_s = $coderef;
			*Slim::Player::Squeezebox2::stream_s = sub {
				my ($client, $params) = @_;

				my $track = _activeTrackForClient($client, $params);
				my $ctype = ($track && blessed($track) && $track->can('content_type')) ? lc($track->content_type || '') : '';

				if (!$ctype || !$VIRTUAL_TYPES{$ctype} || ref $params ne 'HASH') {
					return $orig_stream_s->(@_);
				}

				my $channels = ($track && blessed($track) && $track->can('channels')) ? int($track->channels || 6) : 6;
				my $capable  = _syncGroupSupports($client, $ctype, $channels);

				my ($fmt_byte, $ch_byte, $force_unity_rg) = ('f', '2', 0);
				if ($capable) {
					if (exists $BITSTREAM_FORMAT_BYTE{$ctype}) {
						$fmt_byte       = $BITSTREAM_FORMAT_BYTE{$ctype};
						$ch_byte        = '?';
						$force_unity_rg = 1;
					} elsif ($ctype eq 'mchflc') {
						my $clamped = $channels > 8 ? 8 : ($channels < 3 ? 6 : $channels);
						$fmt_byte = 'f';
						$ch_byte  = chr(ord('0') + $clamped);
					}
				}

				# Pass 'flc' into Squeezebox::stream_s so it builds a clean 24-byte header without mp3 fallback warnings
				my %local_params = %$params;
				$local_params{format} = 'flc';

				my $orig_sendFrame = \&Slim::Player::Squeezebox::sendFrame;
				local *Slim::Player::Squeezebox::sendFrame = sub {
					my ($c, $type, $dataRef) = @_;
					if (defined $type && $type eq 'strm' && ref $dataRef eq 'SCALAR' && length($$dataRef) >= 24 && substr($$dataRef, 0, 1) eq 's') {
						my $patched = $$dataRef;
						substr($patched, 2, 1, $fmt_byte);
						substr($patched, 5, 1, $ch_byte);
						if ($force_unity_rg) {
							substr($patched, 14, 4, pack('N', 0x10000));
						}
						$dataRef = \$patched;
					}
					return $orig_sendFrame->($c, $type, $dataRef);
				};

				return $orig_stream_s->($client, \%local_params);
			};
		}
	}

	# 5. Fallback for Slim::Menu::TrackInfo::tagDump ("View Tags") when Audio::Scan
	#    fails or returns no tags (e.g. mp4a-A9 DTS-HD MA .m4a lacking esds 0x05, or .mka)
	if (!$orig_tagDump) {
		eval { require Slim::Menu::TrackInfo };
		my $coderef = Slim::Menu::TrackInfo->can('tagDump');
		if ($coderef) {
			$orig_tagDump = $coderef;
			*Slim::Menu::TrackInfo::tagDump = sub {
				my ($client, $callback, $params, $path, $key, $title) = @_;

				return $orig_tagDump->(@_) unless defined $path && !ref $path;

				my $clean_path = $path;
				my $anchor;
				if ($clean_path =~ s/#([^#]+)$//) {
					$anchor = $1;
				}

				my $is_mka = ($clean_path =~ /\.mka$/i) ? 1 : 0;
				my $skip_native = 0;
				if (!$is_mka && $clean_path =~ /\.(?:m4a|mp4)$/i && -f $clean_path) {
					my $mp4_info = Plugins::MultichannelAudio::Format::Wrapper::_peekMp4Info($clean_path);
					$skip_native = 1 if $mp4_info && $mp4_info->{skip_native};
				}

				# Fast path: let native Audio::Scan handle all non-MKA files that it parses cleanly
				if (!$is_mka && !$skip_native && -f $clean_path) {
					require Audio::Scan;
					my $s = do {
						local $ENV{AUDIO_SCAN_NO_ARTWORK} = 1;
						eval { Audio::Scan->scan_tags($clean_path) };
					};
					if (!$@ && ref $s eq 'HASH' && ref $s->{tags} eq 'HASH' && keys %{ $s->{tags} }) {
						return $orig_tagDump->(@_);
					}
				}

				# Fallback: pure-Perl MP4 ilst raw_tags for .m4a/.mp4 (matches native Audio::Scan View Tags
				# without ffprobe container noise/duplicates), or Wrapper::_probeFile for .mka/others.
				if (-f $clean_path) {
					my %tags;
					my $is_mp4 = (!$is_mka && $clean_path =~ /\.(?:m4a|mp4)$/i) ? 1 : 0;

					if ($is_mp4) {
						my $mp4_meta = eval {
							require Plugins::MultichannelAudio::Format::MP4;
							Plugins::MultichannelAudio::Format::MP4->parse($clean_path, { with_cover => 0 });
						};
						if (ref $mp4_meta eq 'HASH' && ref $mp4_meta->{raw_tags} eq 'HASH') {
							for my $rk (sort keys %{ $mp4_meta->{raw_tags} }) {
								my $rv = $mp4_meta->{raw_tags}{$rk};
								my $dk = $rk;
								$dk =~ s/^----:com\.apple\.iTunes://i;
								$tags{$dk} = $rv;
							}
							if ($mp4_meta->{has_cover} && $mp4_meta->{cover_len}) {
								$tags{COVR} = $mp4_meta->{cover_len};
							}
						}
					}

					if (!keys %tags) {
						my $probe = eval { Plugins::MultichannelAudio::Format::Wrapper::_probeFile($clean_path) };
						if (ref $probe eq 'HASH') {
							%tags = %{ $probe->{tags} || {} };

							# Merge matching chapter tags for multi-chapter .mka#start-end URLs
							if ($is_mka && defined $anchor && $anchor =~ /^([\d.]+)-([\d.]+)$/ && ref $probe->{chapters} eq 'ARRAY') {
								my $a_start = $1 + 0;
								for my $ch (@{ $probe->{chapters} }) {
									my $cs = ($ch->{start_time} // 0) + 0;
									my $ce = ($ch->{end_time}   // 0) + 0;
									if (abs($cs - $a_start) < 0.05 && $ce > $cs && ref $ch->{tags} eq 'HASH') {
										delete $tags{TITLE};
										while (my ($ck, $cv) = each %{ $ch->{tags} }) {
											$tags{ uc($ck) } = $cv if defined $cv && (ref $cv eq 'ARRAY' ? scalar(@$cv) : length($cv));
										}
										last;
									}
								}
							}
						}
					}

					if (keys %tags) {
						my $menu       = [];
						my $colon      = Slim::Utils::Strings::cstring($client, 'COLON');
						my $bytes      = Slim::Utils::Strings::cstring($client, 'BYTES');
						my $filter_key = $key || '';

						for my $k (sort { lc($a) cmp lc($b) || $a cmp $b } keys %tags) {
							next if $filter_key && $k ne $filter_key;
							my $raw_v = $tags{$k};
							next unless defined $raw_v;
							my $v;
							if (ref $raw_v eq 'ARRAY') {
								my @parts = map {
									defined $_ ? (length($_) > 256 ? '(' . length($_) . " $bytes)" : $_) : ()
								} @$raw_v;
								next unless @parts;
								$v = '[ ' . join(', ', @parts) . ' ]';
							} else {
								$v = (length($raw_v) > 256) ? '(' . length($raw_v) . " $bytes)" : $raw_v;
							}
							push @$menu, {
								type => 'text',
								name => ($title || $k) . "$colon $v",
							};
						}

						if (scalar @$menu) {
							if ($callback && ref $callback) {
								$callback->($menu);
								return;
							}
							return $menu;
						}
					}
				}

				return $orig_tagDump->(@_);
			};
		}
	}

	# 6. Preserve #start-end chapter anchor on mka:// tracks in TrackInfo "View Tags" menu items
	if (!$orig_trackinfo_menu) {
		eval { require Slim::Menu::TrackInfo };
		my $coderef = Slim::Menu::TrackInfo->can('menu');
		if ($coderef) {
			$orig_trackinfo_menu = $coderef;
			*Slim::Menu::TrackInfo::menu = sub {
				my $feed = $orig_trackinfo_menu->(@_);
				if (ref $feed eq 'HASH' && defined $feed->{play}
					&& $feed->{play} =~ m{^mka://}i && $feed->{play} =~ /(#[^#]+)$/)
				{
					my $frag = $1;
					my @queue = (ref $feed->{items} eq 'ARRAY') ? @{ $feed->{items} } : ();
					while (my $item = shift @queue) {
						next unless ref $item eq 'HASH';
						if (ref $item->{items} eq 'ARRAY') {
							push @queue, @{ $item->{items} };
						}
						if (ref $item->{url} eq 'CODE'
							&& ($item->{url} == \&Slim::Menu::TrackInfo::tagDump || ($orig_tagDump && $item->{url} == $orig_tagDump))
							&& ref $item->{passthrough} eq 'ARRAY'
							&& defined $item->{passthrough}[0]
							&& !ref $item->{passthrough}[0]
							&& $item->{passthrough}[0] =~ /\.mka$/i)
						{
							$item->{passthrough}[0] .= $frag;
						}
					}
				}
				return $feed;
			};
		}
	}
}

sub _removeHooks {
	no warnings 'redefine';
	*Slim::Formats::classForFormat                       = $orig_classForFormat       if $orig_classForFormat;
	*Slim::Player::TranscodingHelper::getConvertCommand2 = $orig_getConvertCommand2   if $orig_getConvertCommand2;
	*Slim::Player::Squeezebox2::canDirectStream          = $orig_canDirectStream      if $orig_canDirectStream;
	*Slim::Player::Squeezebox2::stream_s                 = $orig_stream_s             if $orig_stream_s;
	*Slim::Utils::Scanner::Local::deleted                = $orig_local_deleted        if $orig_local_deleted;
	*Slim::Player::ProtocolHandlers::isValidRemoteHandler = $orig_isValidRemoteHandler if $orig_isValidRemoteHandler;
	*Slim::Utils::Misc::pathFromFileURL                  = $orig_pathFromFileURL      if $orig_pathFromFileURL;
	*Slim::Music::Info::isFileURL                        = $orig_isFileURL            if $orig_isFileURL;
	*Slim::Utils::ImageResizer::resize                   = $orig_image_resize         if $orig_image_resize;
	*Slim::Menu::TrackInfo::tagDump                      = $orig_tagDump              if $orig_tagDump;
	*Slim::Menu::TrackInfo::menu                         = $orig_trackinfo_menu       if $orig_trackinfo_menu;

	for my $vtype (keys %PRIOR_TAG_CLASSES) {
		$Slim::Formats::tagClasses{$vtype} = $PRIOR_TAG_CLASSES{$vtype};
		if (defined $PRIOR_LOADED_TAG_CLASSES{$vtype}) {
			$Slim::Formats::loadedTagClasses{$vtype} = $PRIOR_LOADED_TAG_CLASSES{$vtype};
		} else {
			delete $Slim::Formats::loadedTagClasses{$vtype};
		}
	}
	for my $vtype (keys %ADDED_TAG_CLASSES) {
		delete $Slim::Formats::tagClasses{$vtype};
		delete $Slim::Formats::loadedTagClasses{$vtype};
	}

	%PRIOR_TAG_CLASSES        = ();
	%PRIOR_LOADED_TAG_CLASSES = ();
	%ADDED_TAG_CLASSES        = ();
	%ORIG_FORMAT_CLASS        = ();

	$orig_classForFormat       = undef;
	$orig_getConvertCommand2   = undef;
	$orig_canDirectStream      = undef;
	$orig_stream_s             = undef;
	$orig_local_deleted        = undef;
	$orig_isValidRemoteHandler = undef;
	$orig_pathFromFileURL      = undef;
	$orig_isFileURL            = undef;
	$orig_image_resize         = undef;
	$orig_tagDump              = undef;
	$orig_trackinfo_menu       = undef;
}

sub playerCapabilities {
	my ($client) = @_;
	return { mch => 0, ec3 => 0, thd => 0, dtshd => 0 } unless $client;

	my $mch   = int(_readClientCap($client, 'mch')   || 0);
	my $ec3   = _readClientCap($client, 'ec3')   ? 1 : 0;
	my $thd   = _readClientCap($client, 'thd')   ? 1 : 0;
	my $dtshd = _readClientCap($client, 'dtshd') ? 1 : 0;

	return {
		mch   => $mch,
		ec3   => $ec3,
		thd   => $thd,
		dtshd => $dtshd,
	};
}

sub isMultichannelCapable {
	my ($client) = @_;
	my $caps = playerCapabilities($client);
	return ($caps->{mch} > 0 || $caps->{ec3} || $caps->{thd} || $caps->{dtshd}) ? 1 : 0;
}

sub _readClientCap {
	my ($client, $cap) = @_;
	return undef unless $client;

	if (blessed($client) && $client->can('capabilities')) {
		my $caps = eval { $client->capabilities() };
		return $caps->{$cap} if ref $caps eq 'HASH' && exists $caps->{$cap};
	}

	if (ref $client) {
		for my $slot (qw(capabilities _capabilities)) {
			my $h = eval { $client->{$slot} };
			return $h->{$cap} if ref $h eq 'HASH' && exists $h->{$cap};
		}
	}

	# LMS stores bare SlimProto HELO tokens (e.g. mch8, ec3, thd, dtshd) in $client->formats()
	if (blessed($client) && $client->can('formats')) {
		my @fmts = eval { $client->formats() };
		if (@fmts == 1 && ref $fmts[0] eq 'ARRAY') {
			@fmts = @{ $fmts[0] };
		}
		for my $f (@fmts) {
			next unless defined $f;
			if (lc($cap) eq 'mch' && $f =~ /^mch=?(\d+)$/i) {
				return int($1);
			}
			return 1 if lc($f) eq lc($cap);
		}
	}

	if (blessed($client) && $client->can('canDo')) {
		my $val = eval { $client->canDo($cap) };
		return $val if defined $val;
	}

	if (blessed($client) && $client->can('deviceData')) {
		my $dd = eval { $client->deviceData() };
		return $dd->{$cap} if ref $dd eq 'HASH' && exists $dd->{$cap};
	}

	return undef;
}

sub _playerSupports {
	my ($client, $ctype, $channels) = @_;
	return 0 unless $client;

	my $caps = playerCapabilities($client);
	return 0 unless ($caps->{mch} > 0 || $caps->{ec3} || $caps->{thd} || $caps->{dtshd});

	my $cprefs  = $prefs->client($client);
	my $enabled = $cprefs->get('player_enabled');
	$enabled = 1 unless defined $enabled;
	return 0 unless $enabled;

	if ($ctype eq 'mchflc') {
		my $max_ch = $caps->{mch} || 0;
		my $override = int($cprefs->get('max_channels') || 0);
		if ($override > 0 && $override < $max_ch) {
			$max_ch = $override;
		}
		return ($max_ch >= $channels && $channels >= 3) ? 1 : 0;
	}

	if ($ctype eq 'ec3' || $ctype eq 'thd' || $ctype eq 'dtshd') {
		my $allow_bs = $cprefs->get('allow_bitstream');
		$allow_bs = 1 unless defined $allow_bs;
		return 0 unless $allow_bs;
		return $caps->{$ctype} ? 1 : 0;
	}

	return 0;
}

sub _syncGroupSupports {
	my ($client, $ctype, $channels) = @_;
	return 0 unless $client;

	my @members = ($client);
	if (blessed($client) && $client->can('isSynced') && $client->isSynced(1) && $client->can('syncedWith')) {
		push @members, $client->syncedWith();
	}

	for my $member (@members) {
		return 0 unless _playerSupports($member, $ctype, $channels);
	}

	return 1;
}

1;
