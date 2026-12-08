// Cầu nối JNI tối giản tới NDI SDK for Android
#include <jni.h>
#include <android/log.h>
#include <cstdint>
#include <Processing.NDI.Lib.h>

#define TAG "C4NDI"

static bool g_initialized = false;

extern "C" JNIEXPORT jlong JNICALL
Java_vn_c4studio_ndiscreen_NdiNative_create(JNIEnv *env, jobject, jstring name) {
    if (!g_initialized) {
        if (!NDIlib_initialize()) {
            __android_log_print(ANDROID_LOG_ERROR, TAG, "NDIlib_initialize thất bại");
            return 0;
        }
        g_initialized = true;
    }
    const char *cname = env->GetStringUTFChars(name, nullptr);
    NDIlib_send_create_t desc;
    desc.p_ndi_name = cname;
    desc.p_groups = nullptr;
    desc.clock_video = false;
    desc.clock_audio = false;
    NDIlib_send_instance_t sender = NDIlib_send_create(&desc);
    env->ReleaseStringUTFChars(name, cname);
    return reinterpret_cast<jlong>(sender);
}

extern "C" JNIEXPORT void JNICALL
Java_vn_c4studio_ndiscreen_NdiNative_destroy(JNIEnv *, jobject, jlong handle) {
    if (handle != 0) NDIlib_send_destroy(reinterpret_cast<NDIlib_send_instance_t>(handle));
}

extern "C" JNIEXPORT jint JNICALL
Java_vn_c4studio_ndiscreen_NdiNative_connections(JNIEnv *, jobject, jlong handle) {
    if (handle == 0) return 0;
    return NDIlib_send_get_no_connections(reinterpret_cast<NDIlib_send_instance_t>(handle), 0);
}

// Khung RGBA (từ ImageReader), gửi đồng bộ: NDI xử lý xong mới trả về
extern "C" JNIEXPORT void JNICALL
Java_vn_c4studio_ndiscreen_NdiNative_sendVideo(JNIEnv *env, jobject, jlong handle, jobject buffer,
                                               jint width, jint height, jint stride,
                                               jint fpsN, jint fpsD) {
    if (handle == 0) return;
    auto *data = static_cast<uint8_t *>(env->GetDirectBufferAddress(buffer));
    if (!data) return;
    NDIlib_video_frame_v2_t f;
    f.xres = width;
    f.yres = height;
    f.FourCC = NDIlib_FourCC_video_type_RGBA;
    f.frame_rate_N = fpsN;
    f.frame_rate_D = fpsD;
    f.picture_aspect_ratio = (float) width / (float) height;
    f.frame_format_type = NDIlib_frame_format_type_progressive;
    f.timecode = NDIlib_send_timecode_synthesize;
    f.p_data = data;
    f.line_stride_in_bytes = stride;
    f.p_metadata = nullptr;
    f.timestamp = 0;
    NDIlib_send_send_video_v2(reinterpret_cast<NDIlib_send_instance_t>(handle), &f);
}

// Âm thanh float planar (FLTP)
extern "C" JNIEXPORT void JNICALL
Java_vn_c4studio_ndiscreen_NdiNative_sendAudio(JNIEnv *env, jobject, jlong handle, jfloatArray planar,
                                               jint samples, jint channels, jint sampleRate) {
    if (handle == 0) return;
    jfloat *p = env->GetFloatArrayElements(planar, nullptr);
    NDIlib_audio_frame_v3_t a;
    a.sample_rate = sampleRate;
    a.no_channels = channels;
    a.no_samples = samples;
    a.timecode = NDIlib_send_timecode_synthesize;
    a.FourCC = NDIlib_FourCC_audio_type_FLTP;
    a.p_data = reinterpret_cast<uint8_t *>(p);
    a.channel_stride_in_bytes = samples * (int) sizeof(float);
    a.p_metadata = nullptr;
    a.timestamp = 0;
    NDIlib_send_send_audio_v3(reinterpret_cast<NDIlib_send_instance_t>(handle), &a);
    env->ReleaseFloatArrayElements(planar, p, JNI_ABORT);
}
