// MocapVideoCore - see MocapVideoCore.h. The tracking pipeline
// mirrors MediaPipe's pose_tracking_cpu graph (detection -> landmark
// ROI tracking), and the skeleton math mirrors Tools/video_to_bvh.py
// (validated end-to-end against the real import pipeline).

#include "Gml/MocapVideoCore.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <string>
#include <vector>

// MSVC's <cmath> does not define M_PI unless _USE_MATH_DEFINES is set
// before the first math include; a local constant is portable everywhere
static constexpr double kPi = 3.14159265358979323846;

#include "tensorflow/lite/core/c/c_api.h"

extern "C"
{
	#include <libavcodec/avcodec.h>
	#include <libavformat/avformat.h>
	#include <libswscale/swscale.h>
	#include <libavutil/imgutils.h>
}

namespace CppProject
{
	namespace MocapVideo
	{
		// -----------------------------------------------------------------
		// Vector / matrix helpers (row-major 3x3, mirroring
		// video_to_bvh.py's plain-list math)
		// -----------------------------------------------------------------

		struct Vec3
		{
			float x = 0.0f, y = 0.0f, z = 0.0f;
		};

		static inline Vec3 operator+(const Vec3& a, const Vec3& b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
		static inline Vec3 operator-(const Vec3& a, const Vec3& b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
		static inline Vec3 operator*(const Vec3& a, float s) { return {a.x * s, a.y * s, a.z * s}; }
		static inline float Dot(const Vec3& a, const Vec3& b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
		static inline Vec3 Cross(const Vec3& a, const Vec3& b)
		{
			return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
		}
		static inline float Len(const Vec3& a) { return std::sqrt(Dot(a, a)); }
		static inline Vec3 Norm(const Vec3& a)
		{
			float l = Len(a);
			if (l < 1e-9f)
				return {0.0f, 0.0f, 0.0f}; // caller falls back
			return a * (1.0f / l);
		}
		static inline Vec3 Lerp(const Vec3& a, const Vec3& b, float t)
		{
			return {a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t};
		}

		struct Mat3
		{
			// row-major: m[row * 3 + col]
			float m[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
		};

		static inline Mat3 operator*(const Mat3& a, const Mat3& b)
		{
			Mat3 r;
			for (int i = 0; i < 3; i++)
				for (int j = 0; j < 3; j++)
					r.m[i * 3 + j] =
						a.m[i * 3 + 0] * b.m[0 * 3 + j] +
						a.m[i * 3 + 1] * b.m[1 * 3 + j] +
						a.m[i * 3 + 2] * b.m[2 * 3 + j];
			return r;
		}

		static inline Mat3 Transpose(const Mat3& a)
		{
			return {a.m[0], a.m[3], a.m[6], a.m[1], a.m[4], a.m[7], a.m[2], a.m[5], a.m[8]};
		}

		static inline Vec3 MatVec(const Mat3& a, const Vec3& v)
		{
			return {
				a.m[0] * v.x + a.m[1] * v.y + a.m[2] * v.z,
				a.m[3] * v.x + a.m[4] * v.y + a.m[5] * v.z,
				a.m[6] * v.x + a.m[7] * v.y + a.m[8] * v.z,
			};
		}

		static inline Vec3 MatCol(const Mat3& a, int col)
		{
			return {a.m[col], a.m[3 + col], a.m[6 + col]};
		}

		static inline Mat3 MatFromCols(const Vec3& x, const Vec3& y, const Vec3& z)
		{
			return {x.x, y.x, z.x, x.y, y.y, z.y, x.z, y.z, z.z};
		}

		static inline Mat3 AxisRot(char axis, float deg)
		{
			float c = std::cos(deg * (float)kPi / 180.0f);
			float s = std::sin(deg * (float)kPi / 180.0f);
			switch (axis)
			{
				case 'X': return {1, 0, 0, 0, c, -s, 0, s, c};
				case 'Y': return {c, 0, s, 0, 1, 0, -s, 0, c};
				default:  return {c, -s, 0, s, c, 0, 0, 0, 1};
			}
		}

		static inline Mat3 MatFromAxis(const Vec3& axis, float deg)
		{
			float r = deg * (float)kPi / 180.0f;
			float c = std::cos(r), s = std::sin(r), t = 1.0f - c;
			float x = axis.x, y = axis.y, z = axis.z;
			return {t*x*x + c,   t*x*y - s*z, t*x*z + s*y,
			        t*x*y + s*z, t*y*y + c,   t*y*z - s*x,
			        t*x*z - s*y, t*y*z + s*x, t*z*z + c};
		}

		// Minimal proper rotation taking unit vector a to unit vector b.
		static inline Mat3 RotAlign(const Vec3& a, const Vec3& b)
		{
			float c = Dot(a, b);
			if (c > 1.0f - 1e-12f)
				return {};
			if (c < -1.0f + 1e-12f)
			{
				Vec3 n = Cross(a, {0.0f, 0.0f, 1.0f});
				if (Dot(n, n) < 1e-6f)
					n = Cross(a, {1.0f, 0.0f, 0.0f});
				n = Norm(n);
				return MatFromAxis(n, 180.0f);
			}
			Vec3 ax = Norm(Cross(a, b));
			return MatFromAxis(ax, std::acos(std::max(-1.0f, std::min(1.0f, c))) * 180.0f / (float)kPi);
		}

		// Orientation whose +Y is `up` and whose +X is `lat` projected
		// perpendicular to up. Returns ok = false when up is degenerate.
		static inline bool FrameFromUpLat(const Vec3& up, const Vec3& lat, Mat3& out)
		{
			Vec3 y = Norm(up);
			if (y.x == 0.0f && y.y == 0.0f && y.z == 0.0f)
				return false;
			Vec3 x = Norm(lat - y * Dot(lat, y));
			if (x.x == 0.0f && x.y == 0.0f && x.z == 0.0f)
			{
				Vec3 n = Cross(y, {0.0f, 0.0f, 1.0f});
				if (Dot(n, n) < 1e-6f)
					n = Cross(y, {1.0f, 0.0f, 0.0f});
				x = Norm(n);
			}
			Vec3 z = Cross(x, y);
			out = MatFromCols(x, y, z);
			return true;
		}

		// Angles (z, x, y) in degrees with
		// m = AxisRot('Z', z) * AxisRot('X', x) * AxisRot('Y', y)
		static inline void DecomposeZXY(const Mat3& m, float out[3])
		{
			float sx = std::max(-1.0f, std::min(1.0f, m.m[7]));
			float x = std::asin(sx);
			float cx = std::cos(x);
			float y, z;
			if (std::abs(cx) > 1e-6f)
			{
				y = std::atan2(-m.m[6], m.m[8]);
				z = std::atan2(-m.m[1], m.m[4]);
			}
			else
			{
				y = 0.0f;
				z = (sx > 0.0f) ? std::atan2(m.m[3], m.m[0])
				                : std::atan2(-m.m[3], m.m[0]);
			}
			out[0] = z * 180.0f / (float)kPi;
			out[1] = x * 180.0f / (float)kPi;
			out[2] = y * 180.0f / (float)kPi;
		}

		// -----------------------------------------------------------------
		// MediaPipe Pose landmark indices
		// -----------------------------------------------------------------

		enum
		{
			LM_NOSE = 0,
			LM_EAR_L = 7, LM_EAR_R = 8,
			LM_SHO_L = 11, LM_SHO_R = 12,
			LM_ELB_L = 13, LM_ELB_R = 14,
			LM_WRI_L = 15, LM_WRI_R = 16,
			LM_HIP_L = 23, LM_HIP_R = 24,
			LM_KNE_L = 25, LM_KNE_R = 26,
			LM_ANK_L = 27, LM_ANK_R = 28,
			LM_TOE_L = 31, LM_TOE_R = 32,
		};

		// -----------------------------------------------------------------
		// Video + model state
		// -----------------------------------------------------------------

		struct PoseRun
		{
			~PoseRun()
			{
				if (interp)
					TfLiteInterpreterDelete(interp);
				if (options)
					TfLiteInterpreterOptionsDelete(options);
				if (model)
					TfLiteModelDelete(model);
				if (detInterp)
					TfLiteInterpreterDelete(detInterp);
				if (detOptions)
					TfLiteInterpreterOptionsDelete(detOptions);
				if (detModel)
					TfLiteModelDelete(detModel);
				if (sws)
					sws_freeContext(sws);
				if (frame)
					av_frame_free(&frame);
				if (packet)
					av_packet_free(&packet);
				if (vctx)
					avcodec_free_context(&vctx);
				if (fmt)
					avformat_close_input(&fmt);
			}

			AVFormatContext* fmt = nullptr;
			AVCodecContext* vctx = nullptr;
			SwsContext* sws = nullptr;
			AVFrame* frame = nullptr;
			AVPacket* packet = nullptr;
			int vstream = -1;
			double fps = 0.0;
			int width = 0, height = 0;
			int swsW = 0, swsH = 0;
			AVPixelFormat swsFormat = AV_PIX_FMT_NONE;

			TfLiteModel* model = nullptr;
			TfLiteInterpreterOptions* options = nullptr;
			TfLiteInterpreter* interp = nullptr;

			// Optional pose detector for the initial person lock
			TfLiteModel* detModel = nullptr;
			TfLiteInterpreterOptions* detOptions = nullptr;
			TfLiteInterpreter* detInterp = nullptr;
			int detSize = 224;           // detector input size

			std::vector<float> tensor;    // 256*256*3 (or the model's size)
			std::vector<float> detTensor; // 224*224*3
			std::vector<uint8_t> rgb;     // decoded frame in RGB24
			std::vector<uint8_t> square;  // letterboxed square RGB
			std::vector<uint8_t> detSquare;
		};

		static bool OpenVideo(PoseRun& run, const std::string& path, std::string& error)
		{
			if (avformat_open_input(&run.fmt, path.c_str(), nullptr, nullptr) != 0)
			{
				error = "cannot open the video file";
				return false;
			}
			if (avformat_find_stream_info(run.fmt, nullptr) < 0)
			{
				error = "cannot read the video streams";
				return false;
			}

			run.vstream = av_find_best_stream(run.fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
			if (run.vstream < 0)
			{
				error = "no video stream in the file";
				return false;
			}

			AVStream* st = run.fmt->streams[run.vstream];
			const AVCodec* codec = avcodec_find_decoder(st->codecpar->codec_id);
			if (!codec)
			{
				error = "unsupported video codec";
				return false;
			}
			run.vctx = avcodec_alloc_context3(codec);
			if (!run.vctx)
			{
				error = "cannot allocate the video decoder";
				return false;
			}
			if (avcodec_parameters_to_context(run.vctx, st->codecpar) < 0)
			{
				error = "cannot read the video parameters";
				return false;
			}
			if (avcodec_open2(run.vctx, codec, nullptr) < 0)
			{
				error = "cannot open the video decoder";
				return false;
			}

			run.fps = (double)st->avg_frame_rate.num / st->avg_frame_rate.den;
			if (run.fps <= 1e-3)
				run.fps = (double)st->r_frame_rate.num / st->r_frame_rate.den;
			if (run.fps <= 1e-3)
				run.fps = 25.0;

			run.width = run.vctx->width;
			run.height = run.vctx->height;

			run.frame = av_frame_alloc();
			run.packet = av_packet_alloc();
			if (!run.frame || !run.packet)
			{
				error = "out of memory";
				return false;
			}
			return true;
		}

		static bool OpenModel(PoseRun& run, const std::string& modelPath,
		                      int threads, std::string& error)
		{
			run.model = TfLiteModelCreateFromFile(modelPath.c_str());
			if (!run.model)
			{
				error = "cannot load the pose model (is Data/Models present?)";
				return false;
			}
			run.options = TfLiteInterpreterOptionsCreate();
			TfLiteInterpreterOptionsSetNumThreads(run.options, threads);
			run.interp = TfLiteInterpreterCreate(run.model, run.options);
			if (!run.interp)
			{
				error = "cannot create the pose interpreter";
				return false;
			}
			if (TfLiteInterpreterAllocateTensors(run.interp) != kTfLiteOk)
			{
				error = "cannot allocate the pose tensors";
				return false;
			}
			return true;
		}

		// -----------------------------------------------------------------
		// Letterbox: fit srcW x srcH into a size x size square with the
		// aspect ratio preserved (nearest-neighbor; the model input is
		// 256x256 regardless so a smoother filter buys nothing), then
		// fill the float tensor with RGB mapped to [lo, hi] (the
		// landmark model wants [0,1], the detector [-1,1]).
		// -----------------------------------------------------------------

		static void Letterbox(const uint8_t* src, int srcW, int srcH,
		                      std::vector<uint8_t>& dst, std::vector<float>& tensor,
		                      int size, float lo = 0.0f, float hi = 1.0f)
		{
			dst.assign((size_t)size * size * 3, 0);
			float scale = (float)size / std::max(srcW, srcH);
			int dw = std::max(1, (int)(srcW * scale + 0.5f));
			int dh = std::max(1, (int)(srcH * scale + 0.5f));
			int ox = (size - dw) / 2;
			int oy = (size - dh) / 2;

			for (int y = 0; y < dh; y++)
			{
				int sy = std::min(srcH - 1, (int)(y / scale + 0.5f));
				const uint8_t* srow = src + (size_t)sy * srcW * 3;
				uint8_t* drow = dst.data() + ((size_t)(oy + y) * size + ox) * 3;
				for (int x = 0; x < dw; x++)
				{
					int sx = std::min(srcW - 1, (int)(x / scale + 0.5f));
					const uint8_t* s = srow + (size_t)sx * 3;
					uint8_t* d = drow + (size_t)x * 3;
					d[0] = s[0];
					d[1] = s[1];
					d[2] = s[2];
				}
			}

			size_t n = (size_t)size * size * 3;
			if (tensor.size() != n)
				tensor.resize(n);
			float k = (hi - lo) / 255.0f;
			for (size_t i = 0; i < n; i++)
				tensor[i] = lo + (float)dst[i] * k;
		}

		// -----------------------------------------------------------------
		// ROI tracking
		// -----------------------------------------------------------------

		struct Roi
		{
			bool full = true; // use the full frame
			float x = 0.0f, y = 0.0f, side = 0.0f; // pixels (square)
			float vx = 0.0f, vy = 0.0f;            // hip velocity (px/frame)
			bool haveHip = false;
			float hipX = 0.0f, hipY = 0.0f;
		};

		// -----------------------------------------------------------------
		// Landmark model inference
		// -----------------------------------------------------------------

		// One model inference: crop the current ROI (regions outside the
		// frame are black, like MediaPipe's ImageToTensorCalculator), run
		// the pose model and decode its outputs the way
		// tensors_to_pose_landmarks_and_segmentation.pbtxt does.
		struct Decode
		{
			float x[33] = {};      // image landmarks, normalized to the tensor
			float y[33] = {};
			float vis[33] = {};    // sigmoid visibility
			float world[33][3] = {};// world landmarks, meters, model space
			float coreVis = 0.0f;  // mean visibility of the 10 core landmarks
			float flag = 0.0f;     // model's person-present score (raw)
			bool ok = false;       // inference succeeded
		};

		static bool Infer(PoseRun& run, const Roi& roi, int tensorSize,
		                  Decode& dec, std::string& error)
		{
			dec.ok = false;
			int cx = 0, cy = 0, cw = run.frame->width, ch = run.frame->height;
			if (!roi.full)
			{
				cx = (int)std::floor(roi.x);
				cy = (int)std::floor(roi.y);
				cw = ch = (int)(roi.side + 0.5f);
				if (cw < 32 || ch < 32)
					return true; // degenerate: treated as no pose
			}

			// Square crop, black outside the frame (scale-preserving, as
			// in MediaPipe - clamping the rect would change the person's
			// size in the tensor and corrupt the world-landmark scale)
			std::vector<uint8_t> crop((size_t)cw * ch * 3, 0);
			int x0 = std::max(0, cx), y0 = std::max(0, cy);
			int x1 = std::min(run.frame->width, cx + cw);
			int y1 = std::min(run.frame->height, cy + ch);
			for (int y = y0; y < y1; y++)
				std::memcpy(&crop[((size_t)(y - cy) * cw + (x0 - cx)) * 3],
				            &run.rgb[(size_t)y * run.frame->width * 3 + (size_t)x0 * 3],
				            (size_t)(x1 - x0) * 3);

			Letterbox(crop.data(), cw, ch, run.square, run.tensor, tensorSize);

			// Model outputs: 0 = 39x5 image landmarks (x/y in tensor
			// pixels, z, visibility and presence as logits), 1 = pose
			// presence flag, 4 = 39x3 world landmarks in meters. The
			// image x/y division and the sigmoid come from
			// TensorsToLandmarksCalculator (input_image_width/height 256,
			// visibility_activation SIGMOID).
			TfLiteTensor* in = TfLiteInterpreterGetInputTensor(run.interp, 0);
			if (TfLiteTensorCopyFromBuffer(in, run.tensor.data(),
			                               run.tensor.size() * sizeof(float)) != kTfLiteOk ||
			    TfLiteInterpreterInvoke(run.interp) != kTfLiteOk)
			{
				error = "pose inference failed";
				return false;
			}
			const TfLiteTensor* img = TfLiteInterpreterGetOutputTensor(run.interp, 0);
			const TfLiteTensor* flag = TfLiteInterpreterGetOutputTensor(run.interp, 1);
			const TfLiteTensor* world = TfLiteInterpreterGetOutputTensor(run.interp, 4);
			const float* imageLm = (const float*)TfLiteTensorData(img);
			const float* worldLm = (const float*)TfLiteTensorData(world);
			const float* flagVal = (const float*)TfLiteTensorData(flag);
			if (!imageLm || !worldLm || !flagVal)
			{
				error = "pose model outputs missing";
				return false;
			}
			dec.flag = flagVal[0];

			for (int i = 0; i < 33; i++)
			{
				dec.x[i] = imageLm[i * 5 + 0] / (float)tensorSize;
				dec.y[i] = imageLm[i * 5 + 1] / (float)tensorSize;
				dec.vis[i] = 1.0f / (1.0f + std::exp(-imageLm[i * 5 + 3]));
				dec.world[i][0] = worldLm[i * 3 + 0];
				dec.world[i][1] = worldLm[i * 3 + 1];
				dec.world[i][2] = worldLm[i * 3 + 2];
			}
			const int core[] = {LM_SHO_L, LM_SHO_R, LM_ELB_L, LM_ELB_R,
			                    LM_HIP_L, LM_HIP_R, LM_KNE_L, LM_KNE_R,
			                    LM_ANK_L, LM_ANK_R};
			float coreVis = 0.0f;
			for (int i = 0; i < 10; i++)
				coreVis += dec.vis[core[i]];
			dec.coreVis = coreVis / 10.0f;
			dec.ok = true;
			return true;
		}

		// -----------------------------------------------------------------
		// Pose detection (the model MediaPipe uses to find the person in
		// a full frame; without it, small people never trigger the
		// landmark model's person flag). Decode mirrors
		// pose_detection_cpu.pbtxt + tflite_tensors_to_detections_calculator
		// and ssd_anchors_calculator with the graph's constants.
		// -----------------------------------------------------------------

		struct Detection
		{
			float score = 0.0f;                  // sigmoid, [0, 1]
			float xmin = 0.0f, ymin = 0.0f;      // image pixels
			float xmax = 0.0f, ymax = 0.0f;
		};

		static bool OpenDetector(PoseRun& run, const std::string& path, int threads)
		{
			run.detModel = TfLiteModelCreateFromFile(path.c_str());
			if (!run.detModel)
				return false; // optional: caller falls back to full-frame lock
			run.detOptions = TfLiteInterpreterOptionsCreate();
			TfLiteInterpreterOptionsSetNumThreads(run.detOptions, threads);
			run.detInterp = TfLiteInterpreterCreate(run.detModel, run.detOptions);
			if (!run.detInterp)
				return false;
			return TfLiteInterpreterAllocateTensors(run.detInterp) == kTfLiteOk;
		}

		// SSD anchors: 5 stride layers (8,16,32,32,32), 2 anchors per cell
		// (aspect 1.0 and the interpolated one), fixed anchor size -
		// exactly the SsdAnchorsCalculator config of
		// pose_detection_cpu.pbtxt, which yields 2254 anchors for the
		// 224x224 input.
		struct Anc
		{
			float x = 0.0f, y = 0.0f, w = 1.0f, h = 1.0f;
		};

		static const std::vector<Anc>& DetectorAnchors()
		{
			static const std::vector<Anc> anchors = [] {
				std::vector<Anc> v;
				const int strides[] = {8, 16, 32, 32, 32};
				for (int s : strides)
				{
					int fm = (224 + s - 1) / s;
					for (int y = 0; y < fm; y++)
						for (int x = 0; x < fm; x++)
							for (int k = 0; k < 2; k++)
								v.push_back({(x + 0.5f) / fm, (y + 0.5f) / fm, 1.0f, 1.0f});
				}
				return v;
			}();
			return anchors;
		}

		// Run the detector on the full frame. Returns false only on
		// inference failure; out.score < 0.5 means "no person".
		static bool Detect(PoseRun& run, int frameW, int frameH, Detection& out,
		                   std::string& error)
		{
			// Letterbox the frame to 224x224, float range [-1, 1]
			Letterbox(run.rgb.data(), frameW, frameH, run.detSquare, run.detTensor,
			          run.detSize, -1.0f, 1.0f);
			TfLiteTensor* in = TfLiteInterpreterGetInputTensor(run.detInterp, 0);
			if (TfLiteTensorCopyFromBuffer(in, run.detTensor.data(),
			                               run.detTensor.size() * sizeof(float)) != kTfLiteOk ||
			    TfLiteInterpreterInvoke(run.detInterp) != kTfLiteOk)
			{
				error = "pose detection failed";
				return false;
			}
			// Output 0: boxes [1, 2254, 12]; output 1: scores [1, 2254, 1]
			const float* boxes = (const float*)TfLiteTensorData(
				TfLiteInterpreterGetOutputTensor(run.detInterp, 0));
			const float* scores = (const float*)TfLiteTensorData(
				TfLiteInterpreterGetOutputTensor(run.detInterp, 1));
			if (!boxes || !scores)
			{
				error = "pose detection outputs missing";
				return false;
			}

			const std::vector<Anc>& anchors = DetectorAnchors();
			int best = -1;
			float bestScore = 0.0f;
			for (size_t i = 0; i < anchors.size(); i++)
			{
				float raw = scores[i];
				if (raw > 100.0f)
					raw = 100.0f;
				else if (raw < -100.0f)
					raw = -100.0f;
				float sc = 1.0f / (1.0f + std::exp(-raw));
				if (sc > bestScore)
				{
					bestScore = sc;
					best = (int)i;
				}
			}
			if (best < 0)
				return true;
			out.score = bestScore;

			// Decode the best box (reverse_output_order -> x, y, w, h;
			// x/y/w/h scale 224; fixed 1x1 anchors)
			const float* b = boxes + (size_t)best * 12;
			const Anc& a = anchors[(size_t)best];
			float xc = b[0] / 224.0f * a.w + a.x;
			float yc = b[1] / 224.0f * a.h + a.y;
			float w = b[2] / 224.0f * a.w;
			float h = b[3] / 224.0f * a.h;

			// Undo the letterbox: tensor [0,1] -> image pixels (the frame
			// content is centered inside the square)
			float sc = (float)run.detSize / std::max(frameW, frameH);
			float ox = (run.detSize - frameW * sc) * 0.5f;
			float oy = (run.detSize - frameH * sc) * 0.5f;
			float px = (xc * run.detSize - ox) / sc;
			float py = (yc * run.detSize - oy) / sc;
			float pw = w * run.detSize / sc;
			float ph = h * run.detSize / sc;
			out.xmin = px - pw * 0.5f;
			out.xmax = px + pw * 0.5f;
			out.ymin = py - ph * 0.5f;
			out.ymax = py + ph * 0.5f;
			return true;
		}

		// Set the tracking ROI from a detection: the bounding box, 25%
		// margin, square on the longer side (pose_detection_to_roi's
		// RectTransformationCalculator: scale_x/y 1.25, square_long).
		static void SetRoiFromDetection(Roi& roi, const Detection& det)
		{
			float w = det.xmax - det.xmin;
			float h = det.ymax - det.ymin;
			float side = std::max(w, h) * 1.25f;
			float cx = (det.xmin + det.xmax) * 0.5f;
			float cy = (det.ymin + det.ymax) * 0.5f;
			if (side < 32.0f)
				return;
			roi.full = false;
			roi.x = cx - side * 0.5f;
			roi.y = cy - side * 0.5f;
			roi.side = side;
			roi.vx = roi.vy = 0.0f;
			roi.haveHip = false;
		}

		// Update the ROI from decoded image landmarks: tight bbox of all
		// landmarks, 25% margin, squared on the longer side - MediaPipe's
		// RectTransformationCalculator (scale_x/y 1.25, square_long) used
		// by pose_landmarks_to_roi. The world-landmark scale is
		// calibrated for exactly this ROI size. The center is predicted
		// along the hip velocity so fast motion does not leave the crop.
		static void UpdateRoi(Roi& roi, const Decode& dec, int frameW, int frameH,
		                      int tensorSize)
		{
			// Current crop in frame pixels
			float cx = roi.full ? 0.0f : roi.x;
			float cy = roi.full ? 0.0f : roi.y;
			float cw = roi.full ? (float)frameW : roi.side;
			float ch = roi.full ? (float)frameH : roi.side;

			// The letterbox scaled the crop's larger side to tensorSize
			float sc = (float)tensorSize / std::max(cw, ch);
			float lx = (tensorSize - cw * sc) * 0.5f;
			float ly = (tensorSize - ch * sc) * 0.5f;

			auto toFrame = [&](float nx, float ny) -> Vec3
			{
				float px = nx * tensorSize;
				float py = ny * tensorSize;
				return {cx + (px - lx) / sc, cy + (py - ly) / sc, 0.0f};
			};

			float minx = 1e9f, miny = 1e9f, maxx = -1e9f, maxy = -1e9f;
			for (int i = 0; i < 33; i++)
			{
				Vec3 p = toFrame(dec.x[i], dec.y[i]);
				minx = std::min(minx, p.x);
				maxx = std::max(maxx, p.x);
				miny = std::min(miny, p.y);
				maxy = std::max(maxy, p.y);
			}

			Vec3 hipL = toFrame(dec.x[LM_HIP_L], dec.y[LM_HIP_L]);
			Vec3 hipR = toFrame(dec.x[LM_HIP_R], dec.y[LM_HIP_R]);
			Vec3 hip = (hipL + hipR) * 0.5f;
			if (roi.haveHip)
			{
				roi.vx = roi.vx * 0.5f + (hip.x - roi.hipX) * 0.5f;
				roi.vy = roi.vy * 0.5f + (hip.y - roi.hipY) * 0.5f;
			}
			roi.hipX = hip.x;
			roi.hipY = hip.y;
			roi.haveHip = true;

			float w = (maxx - minx) * 1.25f;
			float h = (maxy - miny) * 1.25f;
			float side = std::max(w, h);
			float ccx = (minx + maxx) * 0.5f + roi.vx;
			float ccy = (miny + maxy) * 0.5f + roi.vy;

			if (side < 32.0f)
			{
				roi.full = true; // lost: fall back to the full frame
				return;
			}
			roi.full = false;
			roi.x = ccx - side * 0.5f;
			roi.y = ccy - side * 0.5f;
			roi.side = side;
		}

		// -----------------------------------------------------------------
		// Run: decode + detect + track
		// -----------------------------------------------------------------

		bool Run(const std::string& videoPath, const std::string& modelPath,
		         const std::string& detectorModelPath, const Settings& settings,
		         Result& result, const std::function<bool(int, int)>& progress)
		{
			PoseRun run;
			std::string error;

			if (!OpenVideo(run, videoPath, error) ||
			    !OpenModel(run, modelPath, settings.threads, error))
			{
				result.error = error;
				return false;
			}

			// Optional: the detector finds small people the landmark
			// model's flag would miss; without it the first lock falls
			// back to running the landmark model on the full frame
			// (works for close-ups)
			if (!detectorModelPath.empty())
				OpenDetector(run, detectorModelPath, settings.threads);

			// The model's actual input size (256 for pose_landmark_full)
			int tensorSize = TfLiteTensorDim(
				TfLiteInterpreterGetInputTensor(run.interp, 0), 1);
			if (tensorSize <= 0)
				tensorSize = 256;

			result.every = std::max(1, settings.every);
			int startFrame = (int)(settings.startSec * run.fps + 0.5);
			long long stopFrame = settings.stopSec > 0.0
				? (long long)(settings.stopSec * run.fps + 0.5)
				: std::numeric_limits<long long>::max();

			result.width = run.width;
			result.height = run.height;

			Roi roi;
			int lastGood = -1;
			int produced = 0, frozen = 0;
			float ema = 1.0f - settings.smoothing; // update factor
			long long frameIndex = 0;
			bool eof = false;

			while (!eof)
			{
				// Decode the next frame (send/receive with drain on EAGAIN)
				bool have = false;
				while (!have)
				{
					if (run.packet->buf)
						av_packet_unref(run.packet);
					int r1 = av_read_frame(run.fmt, run.packet);
					if (r1 < 0)
					{
						// Flush the decoder
						avcodec_send_packet(run.vctx, nullptr);
						while (true)
						{
							int r2 = avcodec_receive_frame(run.vctx, run.frame);
							if (r2 == AVERROR(EAGAIN) || r2 == AVERROR_EOF)
								break;
							if (r2 < 0)
							{
								eof = true;
								break;
							}
							// handle below in the outer loop? flush frames
							// are processed here
							have = true;
							break;
						}
						if (!have)
							eof = true;
						break;
					}
					if (run.packet->stream_index != run.vstream)
						continue;
					if (avcodec_send_packet(run.vctx, run.packet) < 0)
					{
						result.error = "video decode failed";
						return false;
					}
					while (true)
					{
						int r2 = avcodec_receive_frame(run.vctx, run.frame);
						if (r2 == AVERROR(EAGAIN) || r2 == AVERROR_EOF)
							break;
						if (r2 < 0)
						{
							eof = true;
							break;
						}
						have = true;
						break;
					}
				}
				if (!have)
					break;

				bool inRange = frameIndex >= startFrame && frameIndex < stopFrame;
				bool want = inRange && ((frameIndex - startFrame) % result.every == 0);

				if (want)
				{
					// (Re)create the RGB converter for this frame's layout
					if (run.swsW != run.frame->width || run.swsH != run.frame->height ||
					    run.swsFormat != (AVPixelFormat)run.frame->format)
					{
						if (run.sws)
							sws_freeContext(run.sws);
						run.sws = sws_getContext(
							run.frame->width, run.frame->height, (AVPixelFormat)run.frame->format,
							run.frame->width, run.frame->height, AV_PIX_FMT_RGB24,
							SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);
						run.swsW = run.frame->width;
						run.swsH = run.frame->height;
						run.swsFormat = (AVPixelFormat)run.frame->format;
					}

					run.rgb.assign((size_t)run.frame->width * run.frame->height * 3, 0);
					uint8_t* dst[1] = {run.rgb.data()};
					int linesize[1] = {run.frame->width * 3};
					sws_scale(run.sws, run.frame->data, run.frame->linesize, 0,
					          run.frame->height, dst, linesize);

					// Initial lock or re-acquisition: run the detector on
					// the full frame and seed the tracking ROI from the
					// best detection (what MediaPipe's
					// pose_detection_to_roi does)
					if (roi.full && run.detInterp)
					{
						Detection det;
						if (Detect(run, run.frame->width, run.frame->height, det,
						           result.error) &&
						    det.score > 0.5f)
							SetRoiFromDetection(roi, det);
					}

					// Model inference on the current ROI; when no
					// detector is available and the frame was tracked
					// from the full-frame fallback, tighten the ROI from
					// the result and re-run once so the world-landmark
					// scale matches the MediaPipe tracking ROI the model
					// was calibrated for.
					bool wasFull = roi.full;
					Decode dec;
					if (!Infer(run, roi, tensorSize, dec, result.error))
						return false;
					if (wasFull && dec.ok && dec.flag > 0.5f)
					{
						// A person is present: tighten the ROI from the
						// result and re-run so the world-landmark scale
						// matches the tracking ROI the model was
						// calibrated for
						UpdateRoi(roi, dec, run.frame->width, run.frame->height,
						          tensorSize);
						if (!roi.full)
						{
							Decode dec2;
							if (!Infer(run, roi, tensorSize, dec2, result.error))
								return false;
							if (dec2.ok)
								dec = dec2;
						}
					}

					if (dec.ok && dec.flag > 0.5f &&
					    dec.coreVis >= settings.minVisibility)
					{
						// World landmarks (model space: x right, y down,
						// z toward camera, meters, hip-centered) -> BVH
						// world (x = person's left, y up, z forward, cm);
						// (x, -y, -z) preserves chirality
						PoseFrame pf;
						for (int i = 0; i < 33; i++)
						{
							float x = dec.world[i][0] * 100.0f;
							float y = -dec.world[i][1] * 100.0f;
							float z = -dec.world[i][2] * 100.0f;
							if (lastGood >= 0 && settings.smoothing > 0.0f)
							{
								const PoseFrame& prev = result.poses[lastGood];
								x = prev.pts[i][0] + (x - prev.pts[i][0]) * ema;
								y = prev.pts[i][1] + (y - prev.pts[i][1]) * ema;
								z = prev.pts[i][2] + (z - prev.pts[i][2]) * ema;
							}
							pf.pts[i][0] = x;
							pf.pts[i][1] = y;
							pf.pts[i][2] = z;
							pf.visibility[i] = dec.vis[i];
						}
						result.poses.push_back(pf);
						lastGood = (int)result.poses.size() - 1;
						produced++;

						UpdateRoi(roi, dec, run.frame->width, run.frame->height,
						          tensorSize);
					}
					else if (lastGood >= 0)
					{
						// Lost the person: freeze at the last good pose
						result.poses.push_back(result.poses[lastGood]);
						produced++;
						frozen++;
						roi.full = true;
					}
					else
					{
						// No lock yet: retry detection on the full frame
						roi.full = true;
					}

					if (progress && !progress(produced, 0))
					{
						result.error = "cancelled";
						return false;
					}
				}

				frameIndex++;
			}

			if (produced == 0)
			{
				result.error = "no usable pose found - is a person clearly visible?";
				return false;
			}

			result.frames = produced;
			result.fps = run.fps / result.every;
			return true;
		}

		// -----------------------------------------------------------------
		// Skeleton construction (mirrors Tools/video_to_bvh.py exactly)
		// -----------------------------------------------------------------

		// Named observed points (BVH world, cm)
		struct Pts
		{
			enum
			{
				SHO_L = 0, SHO_R, ELB_L, ELB_R, WRI_L, WRI_R,
				HIP_L, HIP_R, KNE_L, KNE_R, ANK_L, ANK_R, TOE_L, TOE_R,
				NOSE, EAR_L, EAR_R,
				HIP_C, SHO_MID, EAR_MID,
				SPINE, SPINE1, SPINE2,
				NECK, HEAD,
				COUNT
			};
			Vec3 v[COUNT] = {};
		};

		// The joint anchor and guide points of one frame (the observed
		// landmark points plus the derived torso/head guides), exactly
		// like video_to_bvh.py's observed_points().
		static void BuildPts(const PoseFrame& pf, Pts& p)
		{
			auto lm = [&](int i) -> Vec3 {
				return {pf.pts[i][0], pf.pts[i][1], pf.pts[i][2]};
			};
			p.v[Pts::SHO_L] = lm(LM_SHO_L);
			p.v[Pts::SHO_R] = lm(LM_SHO_R);
			p.v[Pts::ELB_L] = lm(LM_ELB_L);
			p.v[Pts::ELB_R] = lm(LM_ELB_R);
			p.v[Pts::WRI_L] = lm(LM_WRI_L);
			p.v[Pts::WRI_R] = lm(LM_WRI_R);
			p.v[Pts::HIP_L] = lm(LM_HIP_L);
			p.v[Pts::HIP_R] = lm(LM_HIP_R);
			p.v[Pts::KNE_L] = lm(LM_KNE_L);
			p.v[Pts::KNE_R] = lm(LM_KNE_R);
			p.v[Pts::ANK_L] = lm(LM_ANK_L);
			p.v[Pts::ANK_R] = lm(LM_ANK_R);
			p.v[Pts::TOE_L] = lm(LM_TOE_L);
			p.v[Pts::TOE_R] = lm(LM_TOE_R);
			p.v[Pts::NOSE] = lm(LM_NOSE);
			p.v[Pts::EAR_L] = lm(LM_EAR_L);
			p.v[Pts::EAR_R] = lm(LM_EAR_R);

			p.v[Pts::HIP_C] = (p.v[Pts::HIP_L] + p.v[Pts::HIP_R]) * 0.5f;
			p.v[Pts::SHO_MID] = (p.v[Pts::SHO_L] + p.v[Pts::SHO_R]) * 0.5f;
			p.v[Pts::EAR_MID] = (p.v[Pts::EAR_L] + p.v[Pts::EAR_R]) * 0.5f;

			// Torso guide points along the hips -> shoulders line
			p.v[Pts::SPINE] = Lerp(p.v[Pts::HIP_C], p.v[Pts::SHO_MID], 0.22f);
			p.v[Pts::SPINE1] = Lerp(p.v[Pts::HIP_C], p.v[Pts::SHO_MID], 0.48f);
			p.v[Pts::SPINE2] = Lerp(p.v[Pts::HIP_C], p.v[Pts::SHO_MID], 0.82f);
			p.v[Pts::NECK] = Lerp(p.v[Pts::SHO_MID], p.v[Pts::EAR_MID], 0.35f);
			p.v[Pts::HEAD] = p.v[Pts::EAR_MID];
		}

		// World orientation of every skeleton joint from the observed
		// points (video_to_bvh.py's joint_world_rotations): multi-child
		// joints (Hips, Spine2) get an up+lateral frame (captures
		// twist); single-bone joints get the minimal rotation aligning
		// their rest bone direction with the observed one; hands and
		// toes inherit; Head is synthesized from up + forward.
		static void JointWorldRot(const Pts& p, Mat3 W[Skeleton::JOINTS])
		{
			const Vec3 Yp = {0.0f, 1.0f, 0.0f};
			const Vec3 Yn = {0.0f, -1.0f, 0.0f};
			const Vec3 Zp = {0.0f, 0.0f, 1.0f};

			Mat3 id = {};

			// Hips: +Y = toward the spine, +X = toward the left hip
			Mat3 m;
			W[0] = FrameFromUpLat(p.v[Pts::SPINE] - p.v[Pts::HIP_C],
			                      p.v[Pts::HIP_L] - p.v[Pts::HIP_R], m) ? m : id;
			// Spine chain: bones point up (+Y at rest)
			Vec3 d = Norm(p.v[Pts::SPINE1] - p.v[Pts::SPINE]);
			W[1] = RotAlign(Yp, (Dot(d, d) > 0.0f) ? d : Yp);
			d = Norm(p.v[Pts::SPINE2] - p.v[Pts::SPINE1]);
			W[2] = RotAlign(Yp, (Dot(d, d) > 0.0f) ? d : Yp);
			// Chest: +Y = toward the neck, +X = toward the left shoulder
			W[3] = FrameFromUpLat(p.v[Pts::NECK] - p.v[Pts::SPINE2],
			                      p.v[Pts::SHO_L] - p.v[Pts::SHO_R], m) ? m : id;
			d = Norm(p.v[Pts::HEAD] - p.v[Pts::NECK]);
			W[4] = RotAlign(Yp, (Dot(d, d) > 0.0f) ? d : Yp);

			// Head: synthesized from up (neck -> ears) and forward
			// (ears -> nose)
			Vec3 up = Norm(p.v[Pts::HEAD] - p.v[Pts::NECK]);
			if (Dot(up, up) <= 0.0f)
				up = Yp;
			Vec3 fwd = p.v[Pts::NOSE] - p.v[Pts::HEAD];
			Vec3 f = Norm(fwd - up * Dot(fwd, up));
			if (Dot(f, f) <= 0.0f)
				f = Zp;
			Vec3 x = Norm(Cross(up, f));
			if (Dot(x, x) <= 0.0f)
				x = {1.0f, 0.0f, 0.0f};
			W[5] = MatFromCols(x, up, f);

			for (int side = 0; side < 2; side++)
			{
				float sgn = side == 0 ? 1.0f : -1.0f; // 0 = Left, 1 = Right
				Vec3 lat = {sgn, 0.0f, 0.0f};
				Vec3 sho = side == 0 ? p.v[Pts::SHO_L] : p.v[Pts::SHO_R];
				Vec3 elb = side == 0 ? p.v[Pts::ELB_L] : p.v[Pts::ELB_R];
				Vec3 wri = side == 0 ? p.v[Pts::WRI_L] : p.v[Pts::WRI_R];
				// Clavicle: +/-X at rest -> chest to shoulder
				Vec3 dc = Norm(sho - p.v[Pts::SPINE2]);
				W[6 + side * 4 + 0] = RotAlign(lat, (Dot(dc, dc) > 0.0f) ? dc : lat);
				// Upper arm / forearm: rest T-pose direction +/-X
				Vec3 da = Norm(elb - sho);
				W[6 + side * 4 + 1] = RotAlign(lat, (Dot(da, da) > 0.0f) ? da : lat);
				Vec3 df = Norm(wri - elb);
				W[6 + side * 4 + 2] = RotAlign(lat, (Dot(df, df) > 0.0f) ? df : lat);
				W[6 + side * 4 + 3] = W[6 + side * 4 + 2]; // hand inherits

				Vec3 hip = side == 0 ? p.v[Pts::HIP_L] : p.v[Pts::HIP_R];
				Vec3 kne = side == 0 ? p.v[Pts::KNE_L] : p.v[Pts::KNE_R];
				Vec3 ank = side == 0 ? p.v[Pts::ANK_L] : p.v[Pts::ANK_R];
				Vec3 toe = side == 0 ? p.v[Pts::TOE_L] : p.v[Pts::TOE_R];
				// Legs: bones point down (-Y at rest)
				Vec3 du = Norm(kne - hip);
				W[14 + side * 4 + 0] = RotAlign(Yn, (Dot(du, du) > 0.0f) ? du : Yn);
				Vec3 dl = Norm(ank - kne);
				W[14 + side * 4 + 1] = RotAlign(Yn, (Dot(dl, dl) > 0.0f) ? dl : Yn);
				// Foot: rest ankle -> toe direction (forward and down)
				Vec3 restToe = Norm({0.0f, -7.0f, 15.0f});
				Vec3 dt = Norm(toe - ank);
				W[14 + side * 4 + 2] = RotAlign(restToe, (Dot(dt, dt) > 0.0f) ? dt : restToe);
				W[14 + side * 4 + 3] = W[14 + side * 4 + 2]; // toes inherit
			}
		}

		bool BuildSkeleton(const Result& result, Skeleton& skel)
		{
			if (result.frames <= 0 || result.poses.empty())
				return false;

			// Uniform scale of the rest skeleton to the observed size
			// (hips -> neck, the rest spine span is 36 cm). The median
			// over all frames is used: the first tracked frame can be a
			// hallucinated pose on a near-empty scene, and occlusions
			// make single frames unreliable.
			std::vector<float> torsos;
			torsos.reserve(result.poses.size());
			for (const PoseFrame& pf : result.poses)
			{
				Pts p;
				BuildPts(pf, p);
				float obs = Len(p.v[Pts::NECK] - p.v[Pts::HIP_C]);
				if (obs > 1e-6f)
					torsos.push_back(obs);
			}
			float scale = 1.0f;
			if (!torsos.empty())
			{
				std::nth_element(torsos.begin(), torsos.begin() + torsos.size() / 2,
				                 torsos.end());
				scale = torsos[torsos.size() / 2] / 36.0f;
			}
			skel.scale = std::max(0.6f, std::min(1.6f, scale));

			skel.frames = result.frames;
			skel.rootPos.resize((size_t)result.frames * 3);
			skel.rotations.resize((size_t)result.frames * Skeleton::JOINTS * 3);

			for (int f = 0; f < result.frames; f++)
			{
				Pts p;
				BuildPts(result.poses[(size_t)f], p);

				Mat3 W[Skeleton::JOINTS];
				JointWorldRot(p, W);

				// Root motion: the observed hip center (in-place motion
				// for real video - the landmarks are hip-centered)
				skel.rootPos[(size_t)f * 3 + 0] = p.v[Pts::HIP_C].x;
				skel.rootPos[(size_t)f * 3 + 1] = p.v[Pts::HIP_C].y;
				skel.rootPos[(size_t)f * 3 + 2] = p.v[Pts::HIP_C].z;

				for (int j = 0; j < Skeleton::JOINTS; j++)
				{
					Mat3 L;
					if (skel.parent[j] < 0)
						L = W[j];
					else
						L = Transpose(W[skel.parent[j]]) * W[j];

					float ang[3];
					DecomposeZXY(L, ang);
					skel.rotations[((size_t)f * Skeleton::JOINTS + j) * 3 + 0] = ang[0];
					skel.rotations[((size_t)f * Skeleton::JOINTS + j) * 3 + 1] = ang[1];
					skel.rotations[((size_t)f * Skeleton::JOINTS + j) * 3 + 2] = ang[2];
				}
			}
			return true;
		}
	}
}
