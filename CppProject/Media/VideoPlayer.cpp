#include "Generated/Scripts.hpp"

#include "Asset/Asset.hpp"
#include "Asset/Sound.hpp"
#include "AppHandler.hpp"
#include "Render/Texture.hpp"

#include <algorithm>
#include <cmath>

extern "C"
{
	#include <libavutil/opt.h>
	#include <libavutil/mathematics.h>
	#include <libavcodec/avcodec.h>
	#include <libavformat/avformat.h>
	#include <libswscale/swscale.h>
	#include <libswresample/swresample.h>
}

namespace CppProject
{
	// Video screens in the animation ("TV" rigs): each timeline object that has
	// a video attached gets one of these players. The GML side positions the
	// player at the current animation time every frame (video_display), so the
	// screen shows the right frame while scrubbing, playing and exporting.
	// Audio is decoded up front into a stereo 16-bit PCM buffer and played
	// through OpenAL directly (2.1's Sound assets are tied to obj_resource
	// lifetimes, which video screens cannot use). It follows the editor
	// playback state (video_audio_update); exports render frame by frame and
	// are silent, like other editor-only audio.
	struct VideoPlayerState
	{
		StringType filename;

		// Demuxing / decoding
		AVFormatContext* fmt = nullptr;
		AVCodecContext* vctx = nullptr;
		SwsContext* sws = nullptr;
		AVFrame* frame = nullptr;
		AVPacket* packet = nullptr;
		int vstream = -1;
		RealType timeBase = 0.0;
		RealType duration = 0.0;

		// Clock (animation time)
		RealType clock = 0.0;
		BoolType eof = false;

		// Frame pipeline (one frame of lookahead)
		QImage pendingImage;
		RealType pendingPts = -1.0;
		QImage image;
		RealType framePts = -1.0;
		Texture* texture = nullptr;

		// Audio (decoded PCM played through OpenAL)
		QByteArray pcm;
		ALuint alBuffer = 0;
		ALuint alSource = 0;
		RealType volume = 1.0;
		BoolType audioStarted = false;

		~VideoPlayerState()
		{
			Close();
		}

		void Close()
		{
			StopAudio();
			audioStarted = false;
			if (alSource)
			{
				alDeleteSources(1, &alSource);
				alSource = 0;
			}
			if (alBuffer)
			{
				alDeleteBuffers(1, &alBuffer);
				alBuffer = 0;
			}
			pcm.clear();
			if (texture)
			{
				delete texture;
				texture = nullptr;
			}
			if (packet)
				av_packet_free(&packet);
			if (frame)
				av_frame_free(&frame);
			if (sws)
			{
				sws_freeContext(sws);
				sws = nullptr;
			}
			if (vctx)
				avcodec_free_context(&vctx);
			if (fmt)
				avformat_close_input(&fmt);

			pendingImage = QImage();
			image = QImage();
			pendingPts = -1.0;
			framePts = -1.0;
			vstream = -1;
			timeBase = duration = clock = 0.0;
			eof = false;
			filename = "";
		}

		BoolType Open(StringType file)
		{
			Close();

			std::string fn = file.ToStdString();
			if (avformat_open_input(&fmt, fn.c_str(), nullptr, nullptr) != 0)
				return false;

			if (avformat_find_stream_info(fmt, nullptr) < 0)
			{
				Close();
				return false;
			}

			vstream = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
			if (vstream < 0)
			{
				Close();
				return false;
			}

			const AVCodec* codec = avcodec_find_decoder(fmt->streams[vstream]->codecpar->codec_id);
			if (!codec)
			{
				Close();
				return false;
			}

			vctx = avcodec_alloc_context3(codec);
			if (avcodec_parameters_to_context(vctx, fmt->streams[vstream]->codecpar) < 0)
			{
				Close();
				return false;
			}

			if (avcodec_open2(vctx, codec, nullptr) < 0)
			{
				Close();
				return false;
			}

			timeBase = av_q2d(fmt->streams[vstream]->time_base);
			if (fmt->duration > 0)
				duration = fmt->duration / (RealType)AV_TIME_BASE;
			else if (fmt->streams[vstream]->duration > 0)
				duration = fmt->streams[vstream]->duration * timeBase;

			sws = sws_getContext(vctx->width, vctx->height, vctx->pix_fmt,
				vctx->width, vctx->height, AV_PIX_FMT_RGBA,
				SWS_BILINEAR, nullptr, nullptr, nullptr);

			frame = av_frame_alloc();
			packet = av_packet_alloc();
			filename = file;

			// Decode the file's audio (any container); silent screen if none
			DecodeAudio();
			return true;
		}

		// Decodes the whole audio stream into 'pcm' (stereo 16-bit, 44.1 kHz)
		// and rewinds the demuxer so video decoding starts from the beginning.
		void DecodeAudio()
		{
			int astream = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, vstream, nullptr, 0);
			if (astream < 0)
				return;

			const AVCodec* acodec = avcodec_find_decoder(fmt->streams[astream]->codecpar->codec_id);
			if (!acodec)
				return;

			AVCodecContext* actx = avcodec_alloc_context3(acodec);
			if (!actx)
				return;
			if (avcodec_parameters_to_context(actx, fmt->streams[astream]->codecpar) < 0 ||
				avcodec_open2(actx, acodec, nullptr) < 0)
			{
				avcodec_free_context(&actx);
				return;
			}

			SwrContext* swr = swr_alloc();
			AVFrame* aframe = av_frame_alloc();
			if (!swr || !aframe)
			{
				if (swr)
					swr_free(&swr);
				if (aframe)
					av_frame_free(&aframe);
				avcodec_free_context(&actx);
				return;
			}

			av_opt_set_chlayout(swr, "in_chlayout", &actx->ch_layout, 0);
			av_opt_set_int(swr, "in_sample_rate", actx->sample_rate, 0);
			av_opt_set_sample_fmt(swr, "in_sample_fmt", actx->sample_fmt, 0);
			av_opt_set_int(swr, "out_channel_count", 2, 0);
			av_opt_set_int(swr, "out_channel_layout", AV_CH_LAYOUT_STEREO, 0);
			av_opt_set_int(swr, "out_sample_rate", 44100, 0);
			av_opt_set_sample_fmt(swr, "out_sample_fmt", AV_SAMPLE_FMT_S16, 0);
			if (swr_init(swr) == 0)
			{
				uint8_t* converted = nullptr;
				int convertedCapacity = 0;
				while (true)
				{
					int ret = av_read_frame(fmt, packet);
					if (ret < 0)
						avcodec_send_packet(actx, nullptr); // flush
					else if (packet->stream_index == astream)
					{
						ret = avcodec_send_packet(actx, packet);
						av_packet_unref(packet);
						if (ret < 0)
							continue;
					}
					else
					{
						av_packet_unref(packet);
						continue;
					}

					while (avcodec_receive_frame(actx, aframe) == 0)
					{
						int outCapacity = (int)av_rescale_rnd(
							swr_get_delay(swr, actx->sample_rate) + aframe->nb_samples,
							44100, actx->sample_rate, AV_ROUND_UP);
						if (outCapacity <= 0)
							continue;

						if (outCapacity > convertedCapacity)
						{
							av_freep(&converted);
							if (av_samples_alloc(&converted, nullptr, 2, outCapacity, AV_SAMPLE_FMT_S16, 1) < 0)
							{
								convertedCapacity = 0;
								break;
							}
							convertedCapacity = outCapacity;
						}

						int outSamples = swr_convert(swr, &converted, outCapacity,
							(const uint8_t**)aframe->extended_data, aframe->nb_samples);
						if (outSamples > 0)
						{
							int bufferSize = av_samples_get_buffer_size(nullptr, 2, outSamples, AV_SAMPLE_FMT_S16, 1);
							if (bufferSize > 0)
								pcm.append((const char*)converted, bufferSize);
						}
					}

					if (ret < 0)
						break; // EOF and decoder flushed
				}
				av_freep(&converted);
			}

			swr_free(&swr);
			av_frame_free(&aframe);
			avcodec_free_context(&actx);

			// Rewind so video decoding starts from the beginning
			av_seek_frame(fmt, vstream, 0, AVSEEK_FLAG_BACKWARD);
			avcodec_flush_buffers(vctx);
			pendingPts = -1.0;
			pendingImage = QImage();
		}

		// RealType seconds of decoded audio
		RealType AudioDuration()
		{
			return (RealType)(pcm.size() / 4) / 44100.0;
		}

		// Uploads the decoded PCM once an output device is available
		void EnsureAudioBuffer()
		{
			if (alBuffer || pcm.isEmpty() || !App->audio.supported)
				return;

			alGenBuffers(1, &alBuffer);
			if (alBuffer)
				alBufferData(alBuffer, AL_FORMAT_STEREO16, pcm.constData(), pcm.size(), 44100);
		}

		// Reads packets until a video frame is decoded; converts it into
		// 'pendingImage'. Returns false at end of file.
		BoolType DecodeNextFrame()
		{
			while (true)
			{
				int ret = av_read_frame(fmt, packet);
				if (ret < 0)
				{
					// End of file: flush the decoder
					avcodec_send_packet(vctx, nullptr);
				}
				else if (packet->stream_index == vstream)
				{
					ret = avcodec_send_packet(vctx, packet);
					av_packet_unref(packet);
					if (ret < 0)
						continue;
				}
				else
				{
					av_packet_unref(packet);
					continue;
				}

				while (avcodec_receive_frame(vctx, frame) == 0)
				{
					if (frame->width <= 0 || frame->height <= 0)
						continue;

					pendingImage = QImage(frame->width, frame->height, QImage::Format_RGBA8888);
					uint8_t* dstBits[4] = { pendingImage.bits(), nullptr, nullptr, nullptr };
					int dstStride[4] = { pendingImage.bytesPerLine(), 0, 0, 0 };
					sws_scale(sws, frame->data, frame->linesize, 0, frame->height, dstBits, dstStride);
					pendingPts = (frame->pts != AV_NOPTS_VALUE
						? frame->pts * timeBase
						: (pendingPts < 0.0 ? 0.0 : pendingPts + 0.04));
					return true;
				}

				if (ret < 0)
					return false; // EOF and nothing more from the decoder
			}
		}

		// Makes the pending frame the displayed frame
		void ShowPendingFrame()
		{
			image = pendingImage;
			framePts = pendingPts;
			pendingPts = -1.0;
			pendingImage = QImage();

			if (texture)
			{
				delete texture;
				texture = nullptr;
			}
			texture = new Texture(image);
		}

		// Advances to the clock: displays every frame whose time has come
		void Advance()
		{
			while (!eof && (pendingPts < 0.0 || pendingPts <= clock))
			{
				if (pendingPts >= 0.0)
					ShowPendingFrame();
				if (!DecodeNextFrame())
					eof = true;
			}
		}

		// Seek the demuxer to just before the target and flush the decoder
		void SeekTo(RealType sec)
		{
			if (duration > 0.0)
				sec = std::clamp(sec, 0.0, duration);

			eof = false;
			clock = sec;
			audioStarted = false; // Allow the audio to start again from here

			av_seek_frame(fmt, vstream,
				(int64_t)(sec / timeBase), AVSEEK_FLAG_BACKWARD);
			avcodec_flush_buffers(vctx);
			pendingPts = -1.0;
			pendingImage = QImage();

			Advance();
		}

		void StartAudio(RealType offset)
		{
			StopAudio();
			if (pcm.isEmpty() || !App->audio.supported)
				return;

			EnsureAudioBuffer();
			if (!alBuffer)
				return;
			if (!alSource)
			{
				alGenSources(1, &alSource);
				if (!alSource)
					return;
			}

			alSourcei(alSource, AL_BUFFER, alBuffer);
			alSourcef(alSource, AL_GAIN, volume);
			alSourcef(alSource, AL_PITCH, 1.0);
			offset = std::clamp(offset, 0.0, AudioDuration());
			if (offset > 0.0)
				alSourcef(alSource, AL_SEC_OFFSET, offset);
			alSourcePlay(alSource);
		}

		void StopAudio()
		{
			if (alSource)
				alSourceStop(alSource);
		}

		ALint AudioState()
		{
			if (!alSource)
				return 0;
			ALint state = 0;
			alGetSourcei(alSource, AL_SOURCE_STATE, &state);
			return state;
		}

		BoolType AudioPlaying()
		{
			return (AudioState() == AL_PLAYING);
		}
	};

	// Video players, one per screen object. GML allocates slots (0-7).
	static VideoPlayerState videoPlayers[8];

	static VideoPlayerState& VideoSlot(IntType slot)
	{
		return videoPlayers[std::clamp<IntType>(slot, 0, 7)];
	}

	// ---- GML interface ----

	IntType video_open(StringType file, IntType slot)
	{
		VideoPlayerState& player = VideoSlot(slot);
		if (!player.Open(file))
			return 0;

		// Show the first frame
		player.Advance();
		return 1;
	}

	void video_close(IntType slot)
	{
		VideoSlot(slot).Close();
	}

	void video_display(RealType timeSec, IntType slot)
	{
		VideoPlayerState& player = VideoSlot(slot);
		if (player.vstream < 0)
			return;

		if (player.duration > 0.0)
			timeSec = std::clamp(timeSec, 0.0, player.duration);

		// Seeking to a new point in the animation (scrubbing, export jumps);
		// small forward steps just advance the decode pipeline
		if (timeSec < player.clock - 0.001 || timeSec > player.clock + 0.3)
			player.SeekTo(timeSec);
		else
			player.clock = timeSec;

		player.Advance();
	}

	void video_audio_update(IntType playing, IntType slot)
	{
		VideoPlayerState& player = VideoSlot(slot);
		if (player.pcm.isEmpty() || !App->audio.supported)
			return;

		// Exports and paused timelines are silent
		if (!playing)
		{
			if (player.AudioPlaying())
				alSourcePause(player.alSource);
			return;
		}

		ALint state = player.AudioState();
		if (state == AL_PLAYING || state == AL_PAUSED)
		{
			// Resume if paused
			if (state == AL_PAUSED)
				alSourcePlay(player.alSource);

			// Follow seeks (scrubbing while playing)
			ALfloat audioPos = 0.0f;
			alGetSourcef(player.alSource, AL_SEC_OFFSET, &audioPos);
			if (std::fabs((RealType)audioPos - player.clock) > 0.3)
				alSourcef(player.alSource, AL_SEC_OFFSET,
					std::clamp(player.clock, 0.0, player.AudioDuration()));
		}
		else if (!player.audioStarted)
		{
			// Start once; if the video's audio ended it stays silent until a seek
			player.StartAudio(player.clock);
			player.audioStarted = true;
		}
	}

	RealType video_duration(IntType slot)
	{
		return VideoSlot(slot).duration;
	}

	IntType video_texture(IntType slot)
	{
		VideoPlayerState& player = VideoSlot(slot);
		if (player.texture)
			return player.texture->GetId();
		return -1;
	}

	IntType video_width(IntType slot)
	{
		VideoPlayerState& player = VideoSlot(slot);
		if (player.vctx)
			return player.vctx->width;
		return 0;
	}

	IntType video_height(IntType slot)
	{
		VideoPlayerState& player = VideoSlot(slot);
		if (player.vctx)
			return player.vctx->height;
		return 0;
	}

	IntType video_has_audio(IntType slot)
	{
		return (VideoSlot(slot).pcm.isEmpty() ? 0 : 1);
	}

	void video_volume(RealType vol, IntType slot)
	{
		VideoPlayerState& player = VideoSlot(slot);
		player.volume = std::clamp(vol, 0.0, 1.0);
		if (player.alSource)
			alSourcef(player.alSource, AL_GAIN, player.volume);
	}

	RealType video_volume_get(IntType slot)
	{
		return VideoSlot(slot).volume;
	}
}
