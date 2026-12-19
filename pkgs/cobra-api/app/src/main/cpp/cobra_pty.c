#include <jni.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

static void throw_io_exception(JNIEnv *env, const char *operation) {
    char message[256];
    snprintf(message, sizeof(message), "%s: %s", operation, strerror(errno));
    jclass exception_class = (*env)->FindClass(env, "java/io/IOException");
    if (exception_class != NULL) {
        (*env)->ThrowNew(env, exception_class, message);
    }
}

static char *copy_jstring(JNIEnv *env, jstring value) {
    const char *utf = (*env)->GetStringUTFChars(env, value, NULL);
    if (utf == NULL) return NULL;
    char *copy = strdup(utf);
    (*env)->ReleaseStringUTFChars(env, value, utf);
    return copy;
}

static void free_strings(char **strings, jsize count) {
    if (strings == NULL) return;
    for (jsize index = 0; index < count; index++) free(strings[index]);
    free(strings);
}

static char **copy_string_array(JNIEnv *env, jobjectArray values, jsize *count) {
    *count = (*env)->GetArrayLength(env, values);
    char **copies = calloc((size_t)*count + 1, sizeof(char *));
    if (copies == NULL) return NULL;

    for (jsize index = 0; index < *count; index++) {
        jstring value = (jstring)(*env)->GetObjectArrayElement(env, values, index);
        if (value == NULL) {
            free_strings(copies, index);
            return NULL;
        }
        copies[index] = copy_jstring(env, value);
        (*env)->DeleteLocalRef(env, value);
        if (copies[index] == NULL) {
            free_strings(copies, index);
            return NULL;
        }
    }
    return copies;
}

JNIEXPORT jlongArray JNICALL
Java_com_shiva2232_orbitx_cobraapi_NativePty_start(
    JNIEnv *env,
    jclass clazz,
    jstring shell_value,
    jstring working_directory_value,
    jobjectArray environment_values,
    jobjectArray argument_values,
    jint columns,
    jint rows
) {
    (void)clazz;
    char *shell = copy_jstring(env, shell_value);
    char *working_directory = copy_jstring(env, working_directory_value);
    jsize environment_count = 0;
    char **environment = copy_string_array(env, environment_values, &environment_count);
    jsize argument_count = 0;
    char **arguments = copy_string_array(env, argument_values, &argument_count);
    if (shell == NULL || working_directory == NULL || environment == NULL || arguments == NULL) {
        free(shell);
        free(working_directory);
        free_strings(environment, environment_count);
        free_strings(arguments, argument_count);
        if (!(*env)->ExceptionCheck(env)) {
            errno = ENOMEM;
            throw_io_exception(env, "prepare shell environment");
        }
        return NULL;
    }

    int master_fd = open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master_fd < 0) {
        throw_io_exception(env, "open /dev/ptmx");
        goto cleanup;
    }

    if (grantpt(master_fd) != 0 || unlockpt(master_fd) != 0) {
        throw_io_exception(env, "initialize pseudo-terminal");
        close(master_fd);
        goto cleanup;
    }

    char slave_path[128];
    if (ptsname_r(master_fd, slave_path, sizeof(slave_path)) != 0) {
        throw_io_exception(env, "resolve pseudo-terminal slave");
        close(master_fd);
        goto cleanup;
    }

    struct winsize window_size = {
        .ws_row = (unsigned short)rows,
        .ws_col = (unsigned short)columns,
    };
    if (ioctl(master_fd, TIOCSWINSZ, &window_size) != 0) {
        throw_io_exception(env, "set initial pseudo-terminal size");
        close(master_fd);
        goto cleanup;
    }

    pid_t child = fork();
    if (child < 0) {
        throw_io_exception(env, "fork shell process");
        close(master_fd);
        goto cleanup;
    }
    if (child == 0) {
        close(master_fd);
        if (setsid() < 0) _exit(126);

        int slave_fd = open(slave_path, O_RDWR);
        if (slave_fd < 0) _exit(126);
        if (ioctl(slave_fd, TIOCSCTTY, 0) != 0) _exit(126);
        if (dup2(slave_fd, STDIN_FILENO) < 0 ||
            dup2(slave_fd, STDOUT_FILENO) < 0 ||
            dup2(slave_fd, STDERR_FILENO) < 0) {
            _exit(126);
        }
        if (slave_fd > STDERR_FILENO) close(slave_fd);
        if (chdir(working_directory) != 0) _exit(126);

        execve(shell, arguments, environment);
        _exit(127);
    }

    free(shell);
    free(working_directory);
    free_strings(environment, environment_count);
    free_strings(arguments, argument_count);
    jlong values[2] = {(jlong)master_fd, (jlong)child};
    jlongArray result = (*env)->NewLongArray(env, 2);
    if (result == NULL) {
        kill(-child, SIGKILL);
        close(master_fd);
        return NULL;
    }
    (*env)->SetLongArrayRegion(env, result, 0, 2, values);
    return result;

cleanup:
    free(shell);
    free(working_directory);
    free_strings(environment, environment_count);
    free_strings(arguments, argument_count);
    return NULL;
}

JNIEXPORT jint JNICALL
Java_com_shiva2232_orbitx_cobraapi_NativePty_resize(
    JNIEnv *env,
    jclass clazz,
    jint master_fd,
    jint process_id,
    jint columns,
    jint rows
) {
    (void)env;
    (void)clazz;
    struct winsize window_size = {
        .ws_row = (unsigned short)rows,
        .ws_col = (unsigned short)columns,
    };
    if (ioctl(master_fd, TIOCSWINSZ, &window_size) != 0) return errno;
    if (kill(-process_id, SIGWINCH) != 0) return errno;
    return 0;
}

JNIEXPORT jint JNICALL
Java_com_shiva2232_orbitx_cobraapi_NativePty_signalProcessGroup(
    JNIEnv *env,
    jclass clazz,
    jint process_id,
    jint signal_number
) {
    (void)env;
    (void)clazz;
    if (signal_number != SIGHUP && signal_number != SIGTERM && signal_number != SIGKILL) {
        return EINVAL;
    }
    if (kill(-process_id, signal_number) != 0) return errno;
    return 0;
}

JNIEXPORT jint JNICALL
Java_com_shiva2232_orbitx_cobraapi_NativePty_waitFor(
    JNIEnv *env,
    jclass clazz,
    jint process_id
) {
    (void)env;
    (void)clazz;
    int status = 0;
    pid_t result;
    do {
        result = waitpid((pid_t)process_id, &status, 0);
    } while (result < 0 && errno == EINTR);
    if (result < 0) return -errno;
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}
