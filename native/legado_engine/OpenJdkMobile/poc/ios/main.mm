#import <Foundation/Foundation.h>
#include <jni.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include <string>
#include <vector>

static double currentRssMB(void) {
    struct mach_task_basic_info info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (double)info.resident_size / (1024.0 * 1024.0);
    }
    return -1.0;
}

static double nowMs(void) {
    return (double)CFAbsoluteTimeGetCurrent() * 1000.0;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "Usage: %s <jvm_home_dir> <poc_jar_path> [iterations]\n", argv[0]);
            return 2;
        }
        const char *jvmHome = argv[1];
        const char *jarPath = argv[2];
        int iterations = (argc >= 4) ? atoi(argv[3]) : 20;

        double rssBefore = currentRssMB();
        double tStart = nowMs();

        std::string homeOpt = std::string("-Djava.home=") + jvmHome;
        std::string cpOpt = std::string("-Djava.class.path=") + jarPath;
        std::string xmxOpt = "-Xmx96m";
        std::string xintOpt = "-Xint";

        JavaVMOption options[4];
        options[0].optionString = (char *)homeOpt.c_str();
        options[1].optionString = (char *)cpOpt.c_str();
        options[2].optionString = (char *)xmxOpt.c_str();
        options[3].optionString = (char *)xintOpt.c_str();

        JavaVMInitArgs vmArgs;
        vmArgs.version = JNI_VERSION_21;
        vmArgs.nOptions = 4;
        vmArgs.options = options;
        vmArgs.ignoreUnrecognized = JNI_TRUE;

        JavaVM *jvm = nullptr;
        JNIEnv *env = nullptr;
        jint rc = JNI_CreateJavaVM(&jvm, (void **)&env, &vmArgs);
        double tVmReady = nowMs();

        if (rc != JNI_OK || !jvm || !env) {
            fprintf(stderr, "FATAL: JNI_CreateJavaVM failed with code %d\n", (int)rc);
            return 1;
        }
        double rssAfterBoot = currentRssMB();
        printf("[PoC] JNI_CreateJavaVM OK in %.1f ms | RSS: %.1f MB -> %.1f MB\n",
               tVmReady - tStart, rssBefore, rssAfterBoot);
        fflush(stdout);

        jclass cls = env->FindClass("com/leaflow/poc/OpenJdkPocBench");
        if (!cls) {
            if (env->ExceptionCheck()) env->ExceptionDescribe();
            fprintf(stderr, "FATAL: FindClass com/leaflow/poc/OpenJdkPocBench failed\n");
            return 1;
        }
        jmethodID mid = env->GetStaticMethodID(cls, "runFullBenchmark", "(I)Ljava/lang/String;");
        if (!mid) {
            if (env->ExceptionCheck()) env->ExceptionDescribe();
            fprintf(stderr, "FATAL: GetStaticMethodID runFullBenchmark failed\n");
            return 1;
        }

        double tCallStart = nowMs();
        jstring jres = (jstring)env->CallStaticObjectMethod(cls, mid, (jint)iterations);
        double tCallEnd = nowMs();

        if (env->ExceptionCheck()) {
            env->ExceptionDescribe();
            fprintf(stderr, "FATAL: Exception during runFullBenchmark\n");
            return 1;
        }
        const char *utf = jres ? env->GetStringUTFChars(jres, nullptr) : "<null>";
        double rssAfterBench = currentRssMB();
        printf("[PoC] Benchmark returned in %.1f ms | Peak/Current RSS: %.1f MB\n",
               tCallEnd - tCallStart, rssAfterBench);
        printf("[PoC] %s\n", utf);
        fflush(stdout);
        if (jres) {
            env->ReleaseStringUTFChars(jres, utf);
        }
        return 0;
    }
}
