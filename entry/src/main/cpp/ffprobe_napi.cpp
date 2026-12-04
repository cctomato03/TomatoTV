#include <napi/native_api.h>
#include <hilog/log.h>
#include <string>
#include <vector>
#include <algorithm>
#include <atomic>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <cstdint>

extern "C" {
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/channel_layout.h>
#include <libavutil/pixfmt.h>
#include <libavutil/time.h>
#include <native_window/external_window.h>
#include <native_buffer/buffer_common.h>
#include <cstdlib>
}

namespace {

constexpr int64_t PROBE_TIMEOUT_US = 8 * 1000 * 1000;
/** 整文件扫描抽 PGS：给足时间（长片 + 千兆内网 REMUX），由 interrupt callback 兜底防死锁 */
constexpr int64_t EXTRACT_TIMEOUT_US = 30LL * 60 * 1000 * 1000;

std::string JsonEscape(const char *input) {
    std::string out;
    if (input == nullptr) {
        return out;
    }
    for (const char *p = input; *p != '\0'; ++p) {
        unsigned char c = static_cast<unsigned char>(*p);
        switch (c) {
            case '\"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8] = {0};
                    snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out += static_cast<char>(c);
                }
        }
    }
    return out;
}

std::string DictValue(AVDictionary *dict, const char *key) {
    if (dict == nullptr) {
        return std::string();
    }
    AVDictionaryEntry *entry = av_dict_get(dict, key, nullptr, 0);
    if (entry == nullptr || entry->value == nullptr) {
        return std::string();
    }
    return std::string(entry->value);
}

const char *StreamTypeName(AVMediaType type) {
    switch (type) {
        case AVMEDIA_TYPE_VIDEO: return "video";
        case AVMEDIA_TYPE_AUDIO: return "audio";
        case AVMEDIA_TYPE_SUBTITLE: return "subtitle";
        default: return "other";
    }
}

bool IsHdr(const AVCodecParameters *par) {
    if (par == nullptr) {
        return false;
    }
    return par->color_trc == AVCOL_TRC_SMPTE2084 || par->color_trc == AVCOL_TRC_ARIB_STD_B67;
}

/**
 * 提取任务的"代"：JS 侧每次切换/取消字幕都会 +1。
 * 正在跑的旧任务在下一次 interrupt 检查时退出，避免切轨后旧任务继续整文件扫描，
 * 长期占用 libuv 工作线程与网络连接（线程池默认只有 4 个 worker，新任务会被拖到超时）。
 */
std::atomic<uint32_t> g_extractGeneration{0};

struct InterruptState {
    int64_t deadline;
    /** probe 不参与取消，只受 deadline 约束 */
    bool cancellable;
    /** 创建任务时捕获的代 */
    uint32_t generation;
};

int InterruptCallback(void *opaque) {
    if (opaque == nullptr) {
        return 0;
    }
    auto *state = static_cast<InterruptState *>(opaque);
    if (av_gettime_relative() > state->deadline) {
        return 1;
    }
    if (state->cancellable &&
        state->generation != g_extractGeneration.load(std::memory_order_relaxed)) {
        return 1;
    }
    return 0;
}

#define FFPROBE_LOG_DOMAIN 0x0001
#define FFPROBE_LOG_TAG "ffprobe"

void LogPrint(const char *fmt, ...) {
    char buffer[512] = {0};
    va_list args;
    va_start(args, fmt);
    vsnprintf(buffer, sizeof(buffer), fmt, args);
    va_end(args);
    OH_LOG_Print(LOG_APP, LOG_INFO, FFPROBE_LOG_DOMAIN, FFPROBE_LOG_TAG, "%{public}s", buffer);
}

/**
 * 回环播放器按 64MB 分段返回带 Content-Length 的响应并主动断开连接。
 * 不开 reconnect 时 FFmpeg 会把它当成响应截断（EIO），整文件扫描会半路失败。
 * 注意不能用 reconnect_at_eof：真正到文件末尾时它会 seek 到末尾空转到总超时。
 */
void ApplyOpenOptions(AVDictionary **options) {
    av_dict_set(options, "timeout", "8000000", 0);
    av_dict_set(options, "rw_timeout", "8000000", 0);
    av_dict_set(options, "reconnect", "1", 0);
    av_dict_set(options, "reconnect_streamed", "1", 0);
    av_dict_set(options, "reconnect_delay_max", "10", 0);
}

/** 只保留目标流，其余设为 AVDISCARD_ALL：MKV/TS 在 demux 层直接跳过，整文件扫描快很多 */
void DiscardOtherStreams(AVFormatContext *fmt, AVStream *target) {
    for (unsigned int i = 0; i < fmt->nb_streams; ++i) {
        AVStream *stream = fmt->streams[i];
        if (stream == nullptr) {
            continue;
        }
        stream->discard = stream == target ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    }
}

std::string DoProbe(const std::string &url) {
    avformat_network_init();
    AVFormatContext *fmt = avformat_alloc_context();
    if (fmt == nullptr) {
        avformat_network_deinit();
        return std::string();
    }
    InterruptState interrupt{av_gettime_relative() + PROBE_TIMEOUT_US, false, 0};
    fmt->interrupt_callback.callback = InterruptCallback;
    fmt->interrupt_callback.opaque = &interrupt;

    AVDictionary *options = nullptr;
    ApplyOpenOptions(&options);
    int ret = avformat_open_input(&fmt, url.c_str(), nullptr, &options);
    av_dict_free(&options);
    if (ret < 0 || fmt == nullptr) {
        LogPrint("probe 打开失败 ret=%d", ret);
        if (fmt != nullptr) {
            avformat_close_input(&fmt);
        }
        avformat_network_deinit();
        return std::string();
    }
    fmt->interrupt_callback.callback = InterruptCallback;
    fmt->interrupt_callback.opaque = &interrupt;
    ret = avformat_find_stream_info(fmt, nullptr);
    if (ret < 0) {
        LogPrint("probe 探测流信息失败 ret=%d", ret);
        avformat_close_input(&fmt);
        avformat_network_deinit();
        return std::string();
    }

    std::string json = "[";
    bool first = true;
    for (unsigned int i = 0; i < fmt->nb_streams; ++i) {
        AVStream *stream = fmt->streams[i];
        if (stream == nullptr || stream->codecpar == nullptr) {
            continue;
        }
        AVCodecParameters *par = stream->codecpar;
        if (par->codec_type != AVMEDIA_TYPE_VIDEO && par->codec_type != AVMEDIA_TYPE_AUDIO &&
            par->codec_type != AVMEDIA_TYPE_SUBTITLE) {
            continue;
        }
        if (!first) {
            json += ",";
        }
        first = false;
        json += "{";
        json += "\"index\":" + std::to_string(stream->index);
        json += ",\"type\":\"" + std::string(StreamTypeName(par->codec_type)) + "\"";
        json += ",\"codec\":\"" + JsonEscape(avcodec_get_name(par->codec_id)) + "\"";
        json += ",\"language\":\"" + JsonEscape(DictValue(stream->metadata, "language").c_str()) + "\"";
        json += ",\"title\":\"" + JsonEscape(DictValue(stream->metadata, "title").c_str()) + "\"";
        if (par->codec_type == AVMEDIA_TYPE_AUDIO) {
            json += ",\"channels\":" + std::to_string(par->ch_layout.nb_channels);
            json += ",\"sampleRate\":" + std::to_string(par->sample_rate);
        }
        if (par->codec_type == AVMEDIA_TYPE_VIDEO) {
            json += ",\"width\":" + std::to_string(par->width);
            json += ",\"height\":" + std::to_string(par->height);
            json += std::string(",\"hdr\":") + (IsHdr(par) ? "true" : "false");
            // AVColorTransferCharacteristic：16=SMPTE2084(PQ/HDR10)，18=ARIB_STD_B67(HLG)
            json += ",\"colorTrc\":" + std::to_string(static_cast<int>(par->color_trc));
        }
        json += "}";
    }
    json += "]";

    long long durationMs = 0;
    if (fmt->duration > 0) {
        durationMs = fmt->duration * 1000LL / AV_TIME_BASE;
    }
    std::string result = "{\"durationMs\":" + std::to_string(durationMs) + ",\"streams\":" + json + "}";

    avformat_close_input(&fmt);
    avformat_network_deinit();
    return result;
}

struct ProbeContext {
    std::string url;
    std::string result;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
};

struct ExtractContext {
    std::string url;
    std::string outputPath;
    int streamIndex = -1;
    /** 任务创建时捕获的提取代；JS 侧取消后与全局代不一致即中止 */
    uint32_t generation = 0;
    /** >0 时从该毫秒位置附近开始扫描（seek），0 表示从头扫描 */
    int64_t startMs = 0;
    std::string result;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
};

void ExecuteProbe(napi_env env, void *data) {
    auto *ctx = static_cast<ProbeContext *>(data);
    if (ctx != nullptr) {
        ctx->result = DoProbe(ctx->url);
    }
}

void CompleteProbe(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<ProbeContext *>(data);
    if (ctx == nullptr) {
        return;
    }
    napi_value value = nullptr;
    napi_create_string_utf8(env, ctx->result.c_str(), ctx->result.size(), &value);
    if (ctx->deferred != nullptr) {
        napi_resolve_deferred(env, ctx->deferred, value);
    }
    if (ctx->work != nullptr) {
        napi_delete_async_work(env, ctx->work);
    }
    delete ctx;
}

napi_value ProbeTracksAsync(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    napi_value promise = nullptr;
    napi_deferred deferred = nullptr;
    napi_create_promise(env, &deferred, &promise);
    char url[8192] = {0};
    size_t urlLen = 0;
    if (argc < 1 ||
        napi_get_value_string_utf8(env, argv[0], url, sizeof(url) - 1, &urlLen) != napi_ok ||
        urlLen == 0) {
        napi_value empty = nullptr;
        napi_create_string_utf8(env, "", 0, &empty);
        napi_resolve_deferred(env, deferred, empty);
        return promise;
    }

    auto *ctx = new ProbeContext();
    ctx->url = std::string(url, urlLen);
    ctx->deferred = deferred;
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "probeTracksAsync", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName, ExecuteProbe, CompleteProbe, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
}

/**
 * 内嵌 PGS 提取：只做 demux，不触碰解码器（ABI 安全）。
 * 把目标字幕流的 PGS 包（0x14 PDS / 0x15 ODS / 0x16 PCS / 0x17 WDS / 0x80 END）
 * 重排为标准 .sup 记录流（13 字节头：PG + PTS + DTS + type + len）写入 outputPath。
 * 成功 resolve outputPath，失败 resolve 空串。
 */
std::string DoExtractPgs(const std::string &url, const std::string &outputPath, int streamIndex,
    uint32_t generation, int64_t startMs) {
    if (generation != g_extractGeneration.load(std::memory_order_relaxed)) {
        return std::string();
    }
    avformat_network_init();
    AVFormatContext *fmt = avformat_alloc_context();
    if (fmt == nullptr) {
        avformat_network_deinit();
        return std::string();
    }
    InterruptState interrupt{av_gettime_relative() + EXTRACT_TIMEOUT_US, true, generation};
    fmt->interrupt_callback.callback = InterruptCallback;
    fmt->interrupt_callback.opaque = &interrupt;

    AVDictionary *options = nullptr;
    ApplyOpenOptions(&options);
    int ret = avformat_open_input(&fmt, url.c_str(), nullptr, &options);
    av_dict_free(&options);
    if (ret < 0 || fmt == nullptr) {
        LogPrint("PGS 打开失败 ret=%d", ret);
        if (fmt != nullptr) {
            avformat_close_input(&fmt);
        }
        avformat_network_deinit();
        return std::string();
    }
    fmt->interrupt_callback.callback = InterruptCallback;
    fmt->interrupt_callback.opaque = &interrupt;
    // TS/M2TS 不探测时 codecpar 不完整，按索引取流可能拿不到目标
    ret = avformat_find_stream_info(fmt, nullptr);
    if (ret < 0) {
        LogPrint("PGS 探测流信息失败 ret=%d", ret);
    }

    AVStream *target = nullptr;
    for (unsigned int i = 0; i < fmt->nb_streams; ++i) {
        AVStream *stream = fmt->streams[i];
        if (stream != nullptr && stream->index == streamIndex && stream->codecpar != nullptr &&
            stream->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) {
            target = stream;
            break;
        }
    }
    if (target == nullptr) {
        // 索引对不上时回退到第一条 PGS 字幕流（TS 的探测索引可能与播放器侧有偏移）
        for (unsigned int i = 0; i < fmt->nb_streams; ++i) {
            AVStream *stream = fmt->streams[i];
            if (stream != nullptr && stream->codecpar != nullptr &&
                stream->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE &&
                stream->codecpar->codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE) {
                target = stream;
                break;
            }
        }
    }
    if (target == nullptr) {
        LogPrint("PGS 目标流不存在 index=%d", streamIndex);
        avformat_close_input(&fmt);
        avformat_network_deinit();
        return std::string();
    }
    DiscardOtherStreams(fmt, target);

    // 从当前播放位置附近开始扫描，而不是每次都从头整文件扫描：
    // 大文件（4K REMUX/REMUX 蓝光）从头扫到观看位置可能要好几分钟，
    // 用户看不到字幕、还会长期占用带宽拖慢播放。
    const AVRational msTimeBase = {1, 1000};
    int64_t skipBeforeMs = 0;
    if (startMs > 0) {
        int64_t seekTs = av_rescale_q(startMs, msTimeBase, target->time_base);
        int seekRet = av_seek_frame(fmt, target->index, seekTs, AVSEEK_FLAG_BACKWARD);
        if (seekRet < 0) {
            LogPrint("PGS 定位失败 ret=%d startMs=%lld", seekRet, static_cast<long long>(startMs));
        } else {
            skipBeforeMs = startMs > 5000 ? startMs - 5000 : 0;
            LogPrint("PGS 已定位 startMs=%lld", static_cast<long long>(startMs));
        }
    }

    FILE *out = fopen(outputPath.c_str(), "wb");
    if (out == nullptr) {
        avformat_close_input(&fmt);
        avformat_network_deinit();
        return std::string();
    }

    AVPacket *pkt = av_packet_alloc();
    bool wroteAny = false;
    bool ioError = false;
    int readRet = 0;
    // .sup 头里的 PTS 固定是 90kHz；MKV 字幕流 time_base 常为 1/1000、
    // m2ts 为 1/90000，必须按流自己的 time_base 换算，否则 MKV 的 PGS 时间会差 90 倍
    const AVRational supTimeBase = {1, 90000};
    while (pkt != nullptr) {
        readRet = av_read_frame(fmt, pkt);
        if (readRet < 0) {
            break;
        }
        bool wroteSegment = false;
        if (pkt->stream_index == target->index && pkt->size >= 3 && pkt->data != nullptr) {
            int64_t pktMs = pkt->pts != AV_NOPTS_VALUE
                ? av_rescale_q(pkt->pts, target->time_base, msTimeBase) : 0;
            if (pktMs < skipBeforeMs) {
                // 定位前的内容不重复写出（seek 会落在关键帧前）
                av_packet_unref(pkt);
                continue;
            }
            int64_t pts = pkt->pts != AV_NOPTS_VALUE
                ? av_rescale_q(pkt->pts, target->time_base, supTimeBase) : 0;
            if (pts < 0) {
                pts = 0;
            }
            // 一个包内可能串联多段（PDS+ODS+PCS+END），与 pgssubdec 的 decode() 一样
            // 逐段切分：type @0，长度 be16 @1..2，负载 @3..，长度不得越过包尾
            const uint8_t *data = pkt->data;
            int remaining = pkt->size;
            while (remaining >= 3) {
                // TS 封装会多出 13 字节 PG 记录头（"PG" + PTS + DTS + type + len），先跳过
                if (remaining >= 13 && data[0] == 0x50 && data[1] == 0x47 &&
                    (data[10] == 0x14 || data[10] == 0x15 || data[10] == 0x16 ||
                     data[10] == 0x17 || data[10] == 0x80)) {
                    int headerLen = (data[11] << 8) | data[12];
                    if (headerLen <= remaining - 13) {
                        data += 13;
                        remaining -= 13;
                        continue;
                    }
                }
                uint8_t type = data[0];
                int segmentLength = (data[1] << 8) | data[2];
                if (segmentLength > remaining - 3) {
                    break;
                }
                if (type == 0x14 || type == 0x15 || type == 0x16 || type == 0x17 || type == 0x80) {
                    uint8_t header[13] = {0};
                    header[0] = 0x50;
                    header[1] = 0x47;  // "PG"
                    header[2] = static_cast<uint8_t>((pts >> 24) & 0xFF);
                    header[3] = static_cast<uint8_t>((pts >> 16) & 0xFF);
                    header[4] = static_cast<uint8_t>((pts >> 8) & 0xFF);
                    header[5] = static_cast<uint8_t>(pts & 0xFF);
                    // DTS 恒 0，SupSubtitle 只读 PTS
                    header[10] = type;
                    header[11] = static_cast<uint8_t>((segmentLength >> 8) & 0xFF);
                    header[12] = static_cast<uint8_t>(segmentLength & 0xFF);
                    if (fwrite(header, 1, sizeof(header), out) != sizeof(header) ||
                        fwrite(data + 3, 1, static_cast<size_t>(segmentLength), out) !=
                            static_cast<size_t>(segmentLength)) {
                        ioError = true;
                        break;
                    }
                    wroteAny = true;
                    wroteSegment = true;
                }
                data += segmentLength + 3;
                remaining -= segmentLength + 3;
            }
        }
        av_packet_unref(pkt);
        if (ioError) {
            break;
        }
        if (wroteSegment) {
            // 立即落盘：JS 侧一边扫描一边按增量解析已写出的记录，不必等整文件扫完
            fflush(out);
        }
    }
    if (pkt != nullptr) {
        av_packet_free(&pkt);
    }
    if (readRet < 0 && readRet != AVERROR_EOF) {
        LogPrint("PGS 读取中断 ret=%d", readRet);
    }
    LogPrint("PGS 提取结束 stream=%d 写出=%d io错误=%d", target->index, wroteAny ? 1 : 0, ioError ? 1 : 0);
    bool flushOk = fclose(out) == 0;
    avformat_close_input(&fmt);
    avformat_network_deinit();

    if (generation != g_extractGeneration.load(std::memory_order_relaxed)) {
        // 用户已切走：删掉半成品，绝不能把截断的记录流当成功结果
        remove(outputPath.c_str());
        return std::string();
    }
    if (ioError || !flushOk || !wroteAny) {
        // 失败时删除半成品，避免上层复用一份截断的字幕缓存
        remove(outputPath.c_str());
        return std::string();
    }
    return outputPath;
}

constexpr int MAX_TEXT_CUE_BYTES = 8 * 1024;
constexpr int64_t DEFAULT_CUE_MS = 3000;
constexpr int64_t MAX_CUE_SPAN_MS = 60 * 1000;
constexpr int64_t MAX_TEXT_OUTPUT_BYTES = 16 * 1024 * 1024;
constexpr size_t MAX_TEXT_CUE_COUNT = 200000;

bool IsBitmapCodec(AVCodecID codecId) {
    switch (codecId) {
        case AV_CODEC_ID_HDMV_PGS_SUBTITLE:
        case AV_CODEC_ID_DVD_SUBTITLE:
        case AV_CODEC_ID_DVB_SUBTITLE:
        case AV_CODEC_ID_XSUB:
        case AV_CODEC_ID_DVB_TELETEXT:
            return true;
        default:
            return false;
    }
}

/** 返回第 count 个逗号之后的位置；不足 count 个逗号时返回 -1 */
int OffsetAfterComma(const char *data, int size, int count) {
    int seen = 0;
    for (int i = 0; i < size; ++i) {
        if (data[i] == ',') {
            ++seen;
            if (seen == count) {
                return i + 1;
            }
        }
    }
    return -1;
}

/**
 * MKV 内嵌 ASS/SSA 的包内容是 assenc 的中间格式：
 * readorder,layer,style,name,marginL,marginR,marginV,effect,Text
 * 纯文本在第 8 个逗号之后（SSA 的 "Marked=" 只是第二字段的一部分，不改变逗号数量）。
 * 少数容器直接给完整 "Dialogue: Layer,Start,End,..." 行，此时文本在第 9 个逗号之后。
 */
std::string AssPayloadToText(const char *data, int size) {
    const char *p = data;
    int remaining = size;
    while (remaining > 0 && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) {
        ++p;
        --remaining;
    }
    if (remaining >= 9 && strncmp(p, "Dialogue:", 9) == 0) {
        p += 9;
        remaining -= 9;
        while (remaining > 0 && (*p == ' ' || *p == '\t')) {
            ++p;
            --remaining;
        }
        int offset = OffsetAfterComma(p, remaining, 9);
        return offset >= 0 ? std::string(p + offset, remaining - offset) : std::string(p, remaining);
    }
    int offset = OffsetAfterComma(p, remaining, 8);
    return offset >= 0 ? std::string(p + offset, remaining - offset) : std::string(p, remaining);
}

/** MOV_TEXT 包：2 字节大端文本长度 + 文本 */
std::string MovTextPayloadToText(const uint8_t *data, int size) {
    if (data == nullptr || size <= 2) {
        return std::string();
    }
    int textLen = (data[0] << 8) | data[1];
    if (textLen > size - 2) {
        textLen = size - 2;
    }
    return textLen > 0 ? std::string(reinterpret_cast<const char *>(data + 2), textLen) : std::string();
}

std::string PayloadToText(const uint8_t *data, int size, AVCodecID codecId) {
    if (data == nullptr || size <= 0) {
        return std::string();
    }
    switch (codecId) {
        case AV_CODEC_ID_ASS:
        case AV_CODEC_ID_SSA: {
            std::string text = AssPayloadToText(reinterpret_cast<const char *>(data), size);
            // 矢量绘图字幕（{\p1}...）去掉标签后只剩路径指令，直接丢弃
            if (text.find("{\\p") != std::string::npos) {
                return std::string();
            }
            return text;
        }
        case AV_CODEC_ID_MOV_TEXT:
            return MovTextPayloadToText(data, size);
        default:
            // SUBRIP/TEXT/WebVTT 等包内容就是纯文本；未知编码也按原文兜底，避免整轨丢失
            return std::string(reinterpret_cast<const char *>(data), static_cast<size_t>(size));
    }
}

/** 清洗单条字幕文本：去 NUL/控制字符、统一换行、压掉空行（SRT 块内空行会截断解析） */
std::string NormalizeCueText(const std::string &raw) {
    std::string out;
    out.reserve(raw.size() < static_cast<size_t>(MAX_TEXT_CUE_BYTES)
        ? raw.size() : static_cast<size_t>(MAX_TEXT_CUE_BYTES));
    bool pendingNewline = false;
    for (size_t i = 0; i < raw.size(); ++i) {
        unsigned char c = static_cast<unsigned char>(raw[i]);
        if (c == 0) {
            continue;
        }
        if (c == '\r' || c == '\n') {
            if (!out.empty()) {
                pendingNewline = true;
            }
            continue;
        }
        if (c < 0x20 && c != '\t') {
            continue;
        }
        if (pendingNewline) {
            out += '\n';
            pendingNewline = false;
        }
        out += (c == '\t') ? ' ' : static_cast<char>(c);
        if (out.size() >= static_cast<size_t>(MAX_TEXT_CUE_BYTES)) {
            break;
        }
    }
    return out;
}

std::string FormatSrtTime(int64_t ms) {
    if (ms < 0) {
        ms = 0;
    }
    char buffer[32] = {0};
    snprintf(buffer, sizeof(buffer), "%02lld:%02lld:%02lld,%03lld",
             static_cast<long long>(ms / 3600000),
             static_cast<long long>((ms / 60000) % 60),
             static_cast<long long>((ms / 1000) % 60),
             static_cast<long long>(ms % 1000));
    return std::string(buffer);
}

struct TextCueItem {
    int64_t startMs;
    int64_t durationMs;
    std::string text;
};

std::string BuildSrt(std::vector<TextCueItem> &items) {
    std::stable_sort(items.begin(), items.end(),
        [](const TextCueItem &a, const TextCueItem &b) { return a.startMs < b.startMs; });

    // MKV 常把同一句拆成多个 block 重复下发，文本相同且时间相邻时合并
    std::vector<TextCueItem> merged;
    merged.reserve(items.size());
    for (size_t i = 0; i < items.size(); ++i) {
        TextCueItem item = items[i];
        if (!merged.empty()) {
            TextCueItem &prev = merged.back();
            int64_t prevEnd = prev.startMs + (prev.durationMs > 0 ? prev.durationMs : DEFAULT_CUE_MS);
            if (prev.text == item.text && item.startMs >= prev.startMs && item.startMs <= prevEnd + 300) {
                if (prev.durationMs <= 0) {
                    int64_t itemEnd = item.startMs + (item.durationMs > 0 ? item.durationMs : DEFAULT_CUE_MS);
                    prev.durationMs = itemEnd - prev.startMs;
                }
                continue;
            }
        }
        merged.push_back(item);
    }

    std::string out;
    char indexBuffer[32] = {0};
    for (size_t i = 0; i < merged.size(); ++i) {
        const TextCueItem &item = merged[i];
        int64_t endMs = item.startMs + (item.durationMs > 0 ? item.durationMs : 0);
        if (endMs <= item.startMs) {
            // 容器没给时长（MKV text block 常见）：下一句开始即本句结束
            endMs = (i + 1 < merged.size()) ? merged[i + 1].startMs : item.startMs + DEFAULT_CUE_MS;
            if (endMs <= item.startMs) {
                endMs = item.startMs + DEFAULT_CUE_MS;
            }
        }
        if (endMs - item.startMs > MAX_CUE_SPAN_MS) {
            endMs = item.startMs + MAX_CUE_SPAN_MS;
        }
        snprintf(indexBuffer, sizeof(indexBuffer), "%lld", static_cast<long long>(i + 1));
        out += indexBuffer;
        out += "\n";
        out += FormatSrtTime(item.startMs);
        out += " --> ";
        out += FormatSrtTime(endMs);
        out += "\n";
        out += item.text;
        out += "\n\n";
        if (out.size() >= static_cast<size_t>(MAX_TEXT_OUTPUT_BYTES)) {
            break;
        }
    }
    return out;
}

/**
 * 内嵌文本字幕提取：只做 demux，把目标轨道的包转换成 SRT 文本返回。
 * ijkplayer 的 timedText 通路对 MKV 无时长文本包处理有缺陷（一句只显示一帧就被清空），
 * 因此统一抽成 SRT 交给页面侧解析渲染。
 * outputPath 非空时同步写增量 SRT（每定稿一句 flush 一次），页面侧可边扫描边显示；
 * 扫描结束后仍以返回值（完整 SRT）为准。
 */
std::string DoExtractText(const std::string &url, int streamIndex, const std::string &outputPath,
    uint32_t generation, int64_t startMs) {
    if (generation != g_extractGeneration.load(std::memory_order_relaxed)) {
        return std::string();
    }
    avformat_network_init();
    AVFormatContext *fmt = avformat_alloc_context();
    if (fmt == nullptr) {
        avformat_network_deinit();
        return std::string();
    }
    InterruptState interrupt{av_gettime_relative() + EXTRACT_TIMEOUT_US, true, generation};
    fmt->interrupt_callback.callback = InterruptCallback;
    fmt->interrupt_callback.opaque = &interrupt;

    AVDictionary *options = nullptr;
    ApplyOpenOptions(&options);
    int ret = avformat_open_input(&fmt, url.c_str(), nullptr, &options);
    av_dict_free(&options);
    if (ret < 0 || fmt == nullptr) {
        LogPrint("文本字幕打开失败 ret=%d", ret);
        if (fmt != nullptr) {
            avformat_close_input(&fmt);
        }
        avformat_network_deinit();
        return std::string();
    }
    fmt->interrupt_callback.callback = InterruptCallback;
    fmt->interrupt_callback.opaque = &interrupt;
    ret = avformat_find_stream_info(fmt, nullptr);
    if (ret < 0) {
        LogPrint("文本字幕探测流信息失败 ret=%d", ret);
    }

    AVStream *target = nullptr;
    if (streamIndex >= 0) {
        for (unsigned int i = 0; i < fmt->nb_streams; ++i) {
            AVStream *stream = fmt->streams[i];
            if (stream != nullptr && stream->index == streamIndex && stream->codecpar != nullptr &&
                stream->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE &&
                !IsBitmapCodec(stream->codecpar->codec_id)) {
                target = stream;
                break;
            }
        }
    }
    if (target == nullptr) {
        // 索引对不上时回退到第一条文本字幕流
        for (unsigned int i = 0; i < fmt->nb_streams; ++i) {
            AVStream *stream = fmt->streams[i];
            if (stream != nullptr && stream->codecpar != nullptr &&
                stream->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE &&
                !IsBitmapCodec(stream->codecpar->codec_id)) {
                target = stream;
                break;
            }
        }
    }
    if (target == nullptr) {
        LogPrint("文本字幕目标流不存在 index=%d", streamIndex);
        avformat_close_input(&fmt);
        avformat_network_deinit();
        return std::string();
    }
    DiscardOtherStreams(fmt, target);

    // 从当前播放位置附近开始扫描（seek），避免每次从头整文件扫描拖慢播放、延迟字幕
    const AVRational seekMsTb = {1, 1000};
    int64_t skipBeforeMs = 0;
    if (startMs > 0) {
        int64_t seekTs = av_rescale_q(startMs, seekMsTb, target->time_base);
        int seekRet = av_seek_frame(fmt, target->index, seekTs, AVSEEK_FLAG_BACKWARD);
        if (seekRet < 0) {
            LogPrint("文本字幕定位失败 ret=%d startMs=%lld", seekRet, static_cast<long long>(startMs));
        } else {
            skipBeforeMs = startMs > 5000 ? startMs - 5000 : 0;
            LogPrint("文本字幕已定位 startMs=%lld", static_cast<long long>(startMs));
        }
    }

    std::vector<TextCueItem> items;
    items.reserve(1024);
    FILE *out = outputPath.empty() ? nullptr : fopen(outputPath.c_str(), "wb");
    size_t writtenBytes = 0;
    int64_t emittedCount = 0;
    TextCueItem pendingCue = {0, 0, std::string()};
    bool hasPending = false;

    // 定稿一句并写入增量文件：最后一句的时长要等下一句起点才能确定，
    // 所以调用方传入下一句起点；规则与 BuildSrt 完全一致
    auto emitCue = [&](const TextCueItem &cue, int64_t nextStartMs) {
        if (out == nullptr || writtenBytes >= static_cast<size_t>(MAX_TEXT_OUTPUT_BYTES)) {
            return;
        }
        int64_t endMs = cue.startMs + (cue.durationMs > 0 ? cue.durationMs : 0);
        if (endMs <= cue.startMs) {
            endMs = nextStartMs > cue.startMs ? nextStartMs : cue.startMs + DEFAULT_CUE_MS;
            if (endMs <= cue.startMs) {
                endMs = cue.startMs + DEFAULT_CUE_MS;
            }
        }
        if (endMs - cue.startMs > MAX_CUE_SPAN_MS) {
            endMs = cue.startMs + MAX_CUE_SPAN_MS;
        }
        std::string block;
        char indexBuffer[32] = {0};
        snprintf(indexBuffer, sizeof(indexBuffer), "%lld", static_cast<long long>(emittedCount + 1));
        block += indexBuffer;
        block += "\n";
        block += FormatSrtTime(cue.startMs);
        block += " --> ";
        block += FormatSrtTime(endMs);
        block += "\n";
        block += cue.text;
        block += "\n\n";
        if (block.size() >= static_cast<size_t>(MAX_TEXT_OUTPUT_BYTES) - writtenBytes) {
            return;
        }
        if (fwrite(block.data(), 1, block.size(), out) != block.size()) {
            return;
        }
        // 立即刷新：页面侧每隔几百毫秒读一次增量
        fflush(out);
        writtenBytes += block.size();
        emittedCount++;
    };

    auto acceptCue = [&](const TextCueItem &cue) {
        if (hasPending) {
            int64_t prevEnd = pendingCue.startMs +
                (pendingCue.durationMs > 0 ? pendingCue.durationMs : DEFAULT_CUE_MS);
            if (pendingCue.text == cue.text && cue.startMs >= pendingCue.startMs &&
                cue.startMs <= prevEnd + 300) {
                // 同句重复包（MKV 常见）：沿用 BuildSrt 的合并规则
                if (pendingCue.durationMs <= 0) {
                    int64_t cueEnd = cue.startMs + (cue.durationMs > 0 ? cue.durationMs : DEFAULT_CUE_MS);
                    pendingCue.durationMs = cueEnd - pendingCue.startMs;
                }
            } else {
                emitCue(pendingCue, cue.startMs);
                pendingCue = cue;
            }
        } else {
            pendingCue = cue;
            hasPending = true;
        }
        items.push_back(cue);
    };

    AVPacket *pkt = av_packet_alloc();
    const AVRational msTimeBase = {1, 1000};
    int64_t lastPtsMs = 0;
    int readRet = 0;
    while (pkt != nullptr) {
        readRet = av_read_frame(fmt, pkt);
        if (readRet < 0) {
            break;
        }
        if (pkt->stream_index == target->index && pkt->size > 0 && pkt->data != nullptr) {
            std::string text = NormalizeCueText(
                PayloadToText(pkt->data, pkt->size, target->codecpar->codec_id));
            if (!text.empty()) {
                int64_t startMs = -1;
                if (pkt->pts != AV_NOPTS_VALUE) {
                    startMs = av_rescale_q(pkt->pts, target->time_base, msTimeBase);
                }
                if (startMs < 0) {
                    // 个别容器不给 pts：沿用上一句时间，避免整轨被丢弃
                    startMs = lastPtsMs;
                }
                if (startMs >= skipBeforeMs) {
                    int64_t durationMs = pkt->duration > 0
                        ? av_rescale_q(pkt->duration, target->time_base, msTimeBase) : 0;
                    acceptCue({startMs, durationMs, text});
                    lastPtsMs = startMs;
                }
            }
        }
        av_packet_unref(pkt);
        if (items.size() >= MAX_TEXT_CUE_COUNT) {
            LogPrint("文本字幕达到条目上限，提前结束 index=%d", target->index);
            break;
        }
    }
    if (pkt != nullptr) {
        av_packet_free(&pkt);
    }
    if (hasPending) {
        emitCue(pendingCue, pendingCue.startMs + DEFAULT_CUE_MS);
    }
    if (out != nullptr) {
        fclose(out);
        out = nullptr;
    }
    if (readRet < 0 && readRet != AVERROR_EOF) {
        LogPrint("文本字幕读取中断 ret=%d", readRet);
    }
    LogPrint("文本字幕提取结束 stream=%d 条目=%d 已写出=%d", target->index,
             static_cast<int>(items.size()), static_cast<int>(emittedCount));
    avformat_close_input(&fmt);
    avformat_network_deinit();

    if (generation != g_extractGeneration.load(std::memory_order_relaxed)) {
        // 用户已切走：删掉半成品，不能当成功结果缓存
        if (!outputPath.empty()) {
            remove(outputPath.c_str());
        }
        return std::string();
    }
    if (items.empty()) {
        if (!outputPath.empty()) {
            remove(outputPath.c_str());
        }
        return std::string();
    }
    return BuildSrt(items);
}

struct ExtractTextContext {
    std::string url;
    /** 非空时同步写增量 SRT，页面侧可边扫描边显示 */
    std::string outputPath;
    int streamIndex = -1;
    uint32_t generation = 0;
    /** >0 时从该毫秒位置附近开始扫描（seek），0 表示从头扫描 */
    int64_t startMs = 0;
    std::string result;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
};

void ExecuteExtractText(napi_env env, void *data) {
    auto *ctx = static_cast<ExtractTextContext *>(data);
    if (ctx != nullptr) {
        ctx->result = DoExtractText(ctx->url, ctx->streamIndex, ctx->outputPath, ctx->generation,
            ctx->startMs);
    }
}

void CompleteExtractText(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<ExtractTextContext *>(data);
    if (ctx == nullptr) {
        return;
    }
    napi_value value = nullptr;
    napi_create_string_utf8(env, ctx->result.c_str(), ctx->result.size(), &value);
    if (ctx->deferred != nullptr) {
        napi_resolve_deferred(env, ctx->deferred, value);
    }
    if (ctx->work != nullptr) {
        napi_delete_async_work(env, ctx->work);
    }
    delete ctx;
}

napi_value ExtractTextAsync(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4] = {nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    napi_value promise = nullptr;
    napi_deferred deferred = nullptr;
    napi_create_promise(env, &deferred, &promise);
    char url[8192] = {0};
    char path[1024] = {0};
    size_t urlLen = 0;
    size_t pathLen = 0;
    int32_t streamIndex = -1;
    int64_t startMs = 0;
    if (argc >= 2) {
        napi_get_value_int32(env, argv[1], &streamIndex);
    }
    if (argc >= 3) {
        // 增量输出路径可选：传了才写 .part 文件，页面侧自己轮询
        size_t parsedLen = 0;
        if (napi_get_value_string_utf8(env, argv[2], path, sizeof(path) - 1, &parsedLen) == napi_ok) {
            pathLen = parsedLen;
        }
    }
    if (argc >= 4) {
        // 起扫位置（毫秒）：>0 时原生先 seek 到该位置附近再扫，避免整文件从头扫描
        napi_get_value_int64(env, argv[3], &startMs);
        if (startMs < 0) {
            startMs = 0;
        }
    }
    if (argc < 2 ||
        napi_get_value_string_utf8(env, argv[0], url, sizeof(url) - 1, &urlLen) != napi_ok ||
        urlLen == 0 || streamIndex < 0) {
        napi_value empty = nullptr;
        napi_create_string_utf8(env, "", 0, &empty);
        napi_resolve_deferred(env, deferred, empty);
        return promise;
    }

    auto *ctx = new ExtractTextContext();
    ctx->url = std::string(url, urlLen);
    ctx->outputPath = std::string(path, pathLen);
    ctx->streamIndex = streamIndex;
    ctx->startMs = startMs;
    ctx->generation = g_extractGeneration.load(std::memory_order_relaxed);
    ctx->deferred = deferred;
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "extractTextAsync", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName, ExecuteExtractText, CompleteExtractText, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
}

void ExecuteExtractPgs(napi_env env, void *data) {
    auto *ctx = static_cast<ExtractContext *>(data);
    if (ctx != nullptr) {
        ctx->result = DoExtractPgs(ctx->url, ctx->outputPath, ctx->streamIndex, ctx->generation,
            ctx->startMs);
    }
}

void CompleteExtractPgs(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<ExtractContext *>(data);
    if (ctx == nullptr) {
        return;
    }
    napi_value value = nullptr;
    napi_create_string_utf8(env, ctx->result.c_str(), ctx->result.size(), &value);
    if (ctx->deferred != nullptr) {
        napi_resolve_deferred(env, ctx->deferred, value);
    }
    if (ctx->work != nullptr) {
        napi_delete_async_work(env, ctx->work);
    }
    delete ctx;
}

napi_value ExtractPgsAsync(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4] = {nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    napi_value promise = nullptr;
    napi_deferred deferred = nullptr;
    napi_create_promise(env, &deferred, &promise);
    char url[8192] = {0};
    char path[1024] = {0};
    size_t urlLen = 0;
    size_t pathLen = 0;
    int32_t streamIndex = -1;
    int64_t startMs = 0;
    if (argc >= 3) {
        napi_get_value_int32(env, argv[2], &streamIndex);
    }
    if (argc >= 4) {
        // 起扫位置（毫秒）：>0 时原生先 seek 到该位置附近再扫
        napi_get_value_int64(env, argv[3], &startMs);
        if (startMs < 0) {
            startMs = 0;
        }
    }
    if (argc < 3 ||
        napi_get_value_string_utf8(env, argv[0], url, sizeof(url) - 1, &urlLen) != napi_ok ||
        urlLen == 0 ||
        napi_get_value_string_utf8(env, argv[1], path, sizeof(path) - 1, &pathLen) != napi_ok ||
        pathLen == 0 || streamIndex < 0) {
        napi_value empty = nullptr;
        napi_create_string_utf8(env, "", 0, &empty);
        napi_resolve_deferred(env, deferred, empty);
        return promise;
    }

    auto *ctx = new ExtractContext();
    ctx->url = std::string(url, urlLen);
    ctx->outputPath = std::string(path, pathLen);
    ctx->streamIndex = streamIndex;
    ctx->startMs = startMs;
    ctx->generation = g_extractGeneration.load(std::memory_order_relaxed);
    ctx->deferred = deferred;
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "extractPgsAsync", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName, ExecuteExtractPgs, CompleteExtractPgs, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
}

/**
 * 取消所有正在进行的字幕提取：已排队/正在扫描的旧任务在下一次 interrupt
 * 检查（打开、读包）时中止，并删除各自的半成品文件。
 * 切轨/关闭字幕时由页面侧调用，避免旧任务长期占用线程池与网络连接。
 */
napi_value CancelExtraction(napi_env env, napi_callback_info info) {
    (void) info;
    g_extractGeneration.fetch_add(1, std::memory_order_relaxed);
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/**
 * 给 XComponent 的 OHNativeWindow 配置 HDR 输出：
 *  - hdrType=1：BT2020 + HLG
 *  - hdrType=2：BT2020 + PQ（HDR10）
 * 返回 0 表示成功，非 0 为错误码。
 */
napi_value ConfigureHdrWindow(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    napi_value result = nullptr;
    if (argc < 2) {
        napi_create_int32(env, -1, &result);
        return result;
    }
    char idText[64] = {0};
    size_t idLen = 0;
    if (napi_get_value_string_utf8(env, argv[0], idText, sizeof(idText) - 1, &idLen) != napi_ok ||
        idLen == 0) {
        napi_create_int32(env, -1, &result);
        return result;
    }
    int32_t hdrType = 0;
    napi_get_value_int32(env, argv[1], &hdrType);
    if (hdrType <= 0) {
        napi_create_int32(env, 0, &result);
        return result;
    }

    uint64_t surfaceId = static_cast<uint64_t>(strtoull(idText, nullptr, 10));
    OHNativeWindow *window = nullptr;
    int32_t ret = OH_NativeWindow_CreateNativeWindowFromSurfaceId(surfaceId, &window);
    if (ret != 0 || window == nullptr) {
        napi_create_int32(env, ret == 0 ? -2 : ret, &result);
        return result;
    }
    OH_NativeBuffer_ColorSpace colorSpace = (hdrType == 1)
        ? OH_COLORSPACE_BT2020_HLG_FULL : OH_COLORSPACE_BT2020_PQ_FULL;
    int32_t csRet = OH_NativeWindow_SetColorSpace(window, colorSpace);

    OH_NativeBuffer_MetadataType metaType = (hdrType == 1)
        ? OH_VIDEO_HDR_HLG : OH_VIDEO_HDR_HDR10;
    int32_t mdRet = OH_NativeWindow_SetMetadataValue(window, OH_HDR_METADATA_TYPE,
        static_cast<int32_t>(sizeof(metaType)),
        reinterpret_cast<uint8_t *>(&metaType));

    OH_NativeWindow_DestroyNativeWindow(window);
    // 高 16 位返回色彩空间结果，低 16 位返回元数据结果，便于日志定位
    int32_t combined = (csRet << 16) | (mdRet & 0xFFFF);
    napi_create_int32(env, combined, &result);
    return result;
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"probeTracksAsync", nullptr, ProbeTracksAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"extractPgsAsync", nullptr, ExtractPgsAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"extractTextAsync", nullptr, ExtractTextAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"cancelExtraction", nullptr, CancelExtraction, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"configureHdrWindow", nullptr, ConfigureHdrWindow, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

}  // namespace

static napi_module ffprobeModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "ffprobe",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterFfprobeModule(void) {
    napi_module_register(&ffprobeModule);
}
