#!/bin/bash
# Tools/qt_stub_setup.sh - build Qt5 header stubs in /tmp for
# syntax-checking CppProject without a Qt installation.
#
# Prerequisite: the qtbase v5.15.19-lts-lgpl tarball extracted to
# /tmp/qtbase (codeload.github.com/qt/qtbase). ~1 min.
#
# Check all app sources afterwards with:
#   find CppProject -name "*.cpp" | grep -v Generated | \
#     xargs -P 8 -I{} g++ -fsyntax-only -std=c++17 -fopenmp -w -fPIC \
#       -DRELEASE_MODE=1 \
#       -I /tmp/qt5/include -I /tmp/qt5/include/QtCore \
#       -I /tmp/qt5/include/QtGui -I /tmp/qt5/include/QtWidgets \
#       -I /tmp/qt5/include/QtNetwork -I /tmp/qtstub \
#       -I CppProject -I CppProject/Generated \
#       -I /tmp/tensorflow-2.19.0 -I /tmp/ffmpeg-5.0 {}
set -e
QT=/tmp/qtbase
INC=/tmp/qt5/include
STUB=/tmp/qtstub

rm -rf $INC $STUB
mkdir -p $INC/QtCore $INC/QtGui $INC/QtWidgets $INC/QtNetwork \
    $INC/QtGui/qpa $STUB/GL $STUB/AL

# 1. Copy the public headers of each module into one flat directory
#    (public headers include each other via "QtCore/x.h" / "x.h", both
#    resolve inside the flat module dir). QPA platform headers (the
#    "qpa/..." includes) go under QtGui/qpa/.
copy_module() {
    local src=$1 mod=$2
    find $src -name "*.h" ! -name "*_p.h" ! -name "*_p_*.h" \
        ! -name "qplatform*.h" ! -path "*/doc/*" \
        | while read -r h; do
            cp -n "$h" "$INC/$mod/" 2>/dev/null || true
        done
}
copy_module $QT/src/corelib QtCore
copy_module $QT/src/gui QtGui
copy_module $QT/src/widgets QtWidgets
cp $QT/src/gui/kernel/qplatform*.h $INC/QtGui/qpa/

# Network classes: a QtNetwork module dir (the app includes
# <QNetworkAccessManager> etc. without a module path, so its headers
# must also be visible as plain names in QtCore)
find $QT/src/network -name "*.h" ! -name "*_p.h" ! -name "*_p_*.h" ! -path "*/doc/*" \
    | while read -r h; do
        cp -n "$h" "$INC/QtNetwork/" 2>/dev/null || true
    done
for h in $INC/QtNetwork/qnetwork*.h $INC/QtNetwork/qtnetwork*.h; do
    b=$(basename "$h")
    [ -f "$INC/QtCore/$b" ] || printf '#include "../QtNetwork/%s"\n' "$b" > "$INC/QtCore/$b"
done

# 2. Class-name forwarders: QFoo -> "qfoo.h". The class name is the
#    last token of the declaration (handles "class Q_CORE_EXPORT Foo")
make_forwarders() {
    local mod=$1
    # Class-name forwarders: QFoo -> "qfoo.h". Pure forward
    # declarations ("class QColor;") are skipped so they cannot hijack
    # the pointer to the defining header; when a header named after
    # the class exists (Qt's convention), it wins.
    find "$INC/$mod" -name "q*.h" -not -path "*/qpa/*" | while read -r h; do
        { grep -hoE "^ *(class|struct|namespace) +([A-Za-z_][A-Za-z0-9_]* +)*Q[A-Za-z0-9_]+" "$h";
          grep -hoE "^ *template *<[^>]*> *class +([A-Za-z_][A-Za-z0-9_]* +)*Q[A-Za-z0-9_]+" "$h"; } | \
            awk '{print $NF}' | sort -u | \
        while read -r cls; do
            # only headers that really declare the class (not just
            # forward-declare it: "class X;" is skipped, "class X {",
            # "class X :" etc. are real)
            grep -qE "^ *(class|struct) +([A-Za-z_][A-Za-z0-9_]* +)*$cls *($|[^ ;])" "$h" || \
            grep -qE "^ *template *<[^>]*> *class +([A-Za-z_][A-Za-z0-9_]* +)*$cls *($|[^ ;])" "$h" || continue
            own=$(printf '%s' "$cls" | tr 'A-Z' 'a-z')
            if [ -f "$INC/$mod/q$own.h" ]; then
                [ -f "$INC/$mod/$cls" ] || printf '#include "q%s.h"\n' "$own" \
                    > "$INC/$mod/$cls"
            else
                [ -f "$INC/$mod/$cls" ] || printf '#include "%s"\n' "$(basename "$h")" \
                    > "$INC/$mod/$cls"
            fi
        done
    done
    # QPlatform* helper classes -> the qpa/ headers
    find "$INC/$mod/qpa" -name "q*.h" 2>/dev/null | while read -r h; do
        grep -hoE "^ *(class|struct) +([A-Za-z_][A-Za-z0-9_]* +)*QPlatform[A-Za-z0-9_]+" "$h" | \
            awk '{print $NF}' | sort -u | \
        while read -r cls; do
            [ -f "$INC/$mod/$cls" ] || printf '#include "qpa/%s"\n' "$(basename "$h")" \
                > "$INC/$mod/$cls"
        done
    done
}
make_forwarders QtCore
make_forwarders QtGui
make_forwarders QtWidgets
make_forwarders QtNetwork

# Header-include forms used inside Qt's own headers
[ -f $INC/QtGui/QOpenGLVersionFunctions ] || \
    printf '#include "qopenglversionfunctions.h"\n' > $INC/QtGui/QOpenGLVersionFunctions
printf '#include "qmath.h"\n' > $INC/QtCore/QtMath

# 3. qconfig.h: every QT_FEATURE_ referenced by these headers (via
#    both QT_FEATURE_x and QT_CONFIG(x)), disabled (-1) except the ones
#    the headers need to work at all. Plus the version macros qglobal
#    unconditionally uses.
{
    echo "#pragma once"
    echo "#define QT_VERSION_MAJOR 5"
    echo "#define QT_VERSION_MINOR 15"
    echo "#define QT_VERSION_PATCH 19"
    {
        find $INC -name "*.h" | xargs grep -hoE "QT_FEATURE_[a-z0-9_]+" 2>/dev/null
        find $INC -name "*.h" | xargs grep -hoE "QT_CONFIG\([a-z0-9_]+\)" 2>/dev/null | \
            sed 's/QT_CONFIG(/QT_FEATURE_/' | tr -d '()'
    } | sort -u | \
        while read -r f; do
            echo "#define $f -1"
        done
    echo "#define QT_FEATURE_regularexpression 1"
    echo "#define QT_FEATURE_thread 1"
} > $STUB/qconfig.h
cp $STUB/qconfig.h $INC/QtCore/qconfig.h
printf '#pragma once\n#include "qconfig.h"\n' > $INC/QtCore/qtcore-config.h
printf '#pragma once\n#include "../QtCore/qconfig.h"\n' > $INC/QtGui/qtgui-config.h
printf '#pragma once\n#include "../QtCore/qconfig.h"\n' > $INC/QtWidgets/qtwidgets-config.h
printf '#pragma once\n#include "../QtCore/qconfig.h"\n' > $INC/QtNetwork/qtnetwork-config.h

# 4. OpenGL / OpenAL stub headers (the app links them for real, but
#    only their declarations are needed for a syntax check). The GL
#    typedefs match Qt's qopenglext.h, which redefines them.
cat > $STUB/GL/gl.h <<'EOF'
#pragma once
#include <stdint.h>
typedef unsigned int GLenum;
typedef unsigned int GLbitfield;
typedef void GLvoid;
typedef signed char GLbyte;
typedef short GLshort;
typedef int GLint;
typedef unsigned char GLboolean;
typedef unsigned char GLubyte;
typedef unsigned short GLushort;
typedef unsigned int GLuint;
typedef int GLsizei;
typedef float GLclampf;
typedef float GLfloat;
typedef double GLclampd;
typedef double GLdouble;
typedef char GLchar;
typedef ptrdiff_t GLsizeiptr;
typedef ptrdiff_t GLintptr;
typedef ptrdiff_t GLsizeiptrARB;
typedef ptrdiff_t GLintptrARB;
typedef int64_t GLint64;
typedef uint64_t GLuint64;
typedef int64_t GLint64EXT;
typedef uint64_t GLuint64EXT;
typedef struct __GLsync* GLsync;
typedef int GLfixed;
typedef unsigned short GLhalf;
typedef unsigned short GLhalfNV;
typedef unsigned int GLhandleARB;
typedef void (*GLDEBUGPROC)(GLenum, GLenum, GLuint, GLenum, GLsizei, const GLchar*, const void*);
typedef void (*GLDEBUGPROCARB)(GLenum, GLenum, GLuint, GLenum, GLsizei, const GLchar*, const void*);
typedef void (*GLDEBUGPROCKHR)(GLenum, GLenum, GLuint, GLenum, GLsizei, const GLchar*, const void*);
typedef void* GLeglImageOES;
#define GL_FALSE 0
#define GL_TRUE 1
extern "C" {
void glClear(GLbitfield mask);
void glClearColor(GLfloat, GLfloat, GLfloat, GLfloat);
void glViewport(GLint, GLint, GLsizei, GLsizei);
void glGenTextures(GLsizei, GLuint*);
void glDeleteTextures(GLsizei, const GLuint*);
void glBindTexture(GLenum, GLuint);
void glTexParameteri(GLenum, GLenum, GLint);
void glPixelStorei(GLenum, GLint);
void glTexImage2D(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void*);
void glDrawArrays(GLenum, GLint, GLsizei);
void glDrawElements(GLenum, GLsizei, GLenum, const void*);
void glEnable(GLenum);
void glDisable(GLenum);
void glBlendFunc(GLenum, GLenum);
void glGetError();
GLuint glCreateShader(GLenum);
void glShaderSource(GLuint, GLsizei, const GLchar* const*, const GLint*);
void glCompileShader(GLuint);
GLuint glCreateProgram();
void glAttachShader(GLuint, GLuint);
void glLinkProgram(GLuint);
void glUseProgram(GLuint);
void glGetShaderiv(GLuint, GLenum, GLint*);
void glGetProgramiv(GLuint, GLenum, GLint*);
void glGetShaderInfoLog(GLuint, GLsizei, GLsizei*, GLchar*);
void glGetProgramInfoLog(GLuint, GLsizei, GLsizei*, GLchar*);
void glDeleteShader(GLuint);
void glDeleteProgram(GLuint);
GLint glGetUniformLocation(GLuint, const GLchar*);
GLint glGetAttribLocation(GLuint, const GLchar*);
void glUniform1f(GLint, GLfloat);
void glUniform2f(GLint, GLfloat, GLfloat);
void glUniform3f(GLint, GLfloat, GLfloat, GLfloat);
void glUniform4f(GLint, GLfloat, GLfloat, GLfloat, GLfloat);
void glUniform1i(GLint, GLint);
void glUniformMatrix4fv(GLint, GLsizei, GLboolean, const GLfloat*);
void glUniformMatrix3fv(GLint, GLsizei, GLboolean, const GLfloat*);
void glEnableVertexAttribArray(GLuint);
void glDisableVertexAttribArray(GLuint);
void glVertexAttribPointer(GLuint, GLint, GLenum, GLboolean, GLsizei, const void*);
void glGenBuffers(GLsizei, GLuint*);
void glDeleteBuffers(GLsizei, const GLuint*);
void glBindBuffer(GLenum, GLuint);
void glBufferData(GLenum, GLsizeiptr, const void*, GLenum);
void glBufferSubData(GLenum, GLintptr, GLsizeiptr, const void*);
void glGenFramebuffers(GLsizei, GLuint*);
void glDeleteFramebuffers(GLsizei, const GLuint*);
void glBindFramebuffer(GLenum, GLuint);
void glFramebufferTexture2D(GLenum, GLenum, GLenum, GLuint, GLint);
void glGenVertexArrays(GLsizei, GLuint*);
void glDeleteVertexArrays(GLsizei, const GLuint*);
void glBindVertexArray(GLuint);
void glReadPixels(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void*);
void glActiveTexture(GLenum);
void glFinish();
void glFlush();
void glScissor(GLint, GLint, GLsizei, GLsizei);
void glDepthFunc(GLenum);
void glDepthMask(GLboolean);
void glCullFace(GLenum);
void glFrontFace(GLenum);
void glLineWidth(GLfloat);
void glColorMask(GLboolean, GLboolean, GLboolean, GLboolean);
void glGetFloatv(GLenum, GLfloat*);
void glGetIntegerv(GLenum, GLint*);
void glGetBooleanv(GLenum, GLboolean*);
void glHint(GLenum, GLenum);
void glClearDepth(GLdouble);
void glDepthRange(GLdouble, GLdouble);
}
EOF

# zlib (declarations only; the app links libz for real)
cat > $STUB/zlib.h <<'EOF'
#pragma once
#include <stddef.h>
typedef struct z_stream_s { const unsigned char* next_in; unsigned int avail_in;
    unsigned long total_in; unsigned char* next_out; unsigned int avail_out;
    unsigned long total_out; char* msg; void* state; void* zalloc; void* zfree;
    void* opaque; int data_type; unsigned long adler; unsigned long reserved; } z_stream;
typedef unsigned long uLong;
typedef unsigned int uInt;
extern "C" {
int deflateInit_(z_stream*, int, const char*, int);
int deflate(z_stream*, int);
int deflateEnd(z_stream*);
int inflateInit_(z_stream*, const char*, int);
int inflate(z_stream*, int);
int inflateEnd(z_stream*);
int inflateReset(z_stream*);
unsigned long crc32(unsigned long, const unsigned char*, unsigned int);
int deflateInit2_(z_stream*, int, int, int, int, int, const char*, int);
int inflateInit2_(z_stream*, int, const char*, int);
const char* zlibVersion();
}
#define Z_NO_FLUSH 0
#define Z_FINISH 4
#define Z_OK 0
#define Z_STREAM_END 1
#define Z_STREAM_ERROR (-2)
#define Z_DATA_ERROR (-3)
#define Z_MEM_ERROR (-4)
#define Z_BUF_ERROR (-5)
#define Z_DEFLATED 8
#define Z_DEFAULT_COMPRESSION (-1)
EOF

cat >> $STUB/GL/gl.h <<'EOF'
// Core enum constants (Qt's qopenglext.h only covers extensions)
#define GL_DEPTH_BUFFER_BIT 0x00000100
#define GL_STENCIL_BUFFER_BIT 0x00000400
#define GL_COLOR_BUFFER_BIT 0x00004000
#define GL_POINTS 0x0000
#define GL_LINES 0x0001
#define GL_LINE_LOOP 0x0002
#define GL_LINE_STRIP 0x0003
#define GL_TRIANGLES 0x0004
#define GL_TRIANGLE_STRIP 0x0005
#define GL_TRIANGLE_FAN 0x0006
#define GL_QUADS 0x0007
#define GL_NEVER 0x0200
#define GL_LESS 0x0201
#define GL_EQUAL 0x0202
#define GL_LEQUAL 0x0203
#define GL_GREATER 0x0204
#define GL_NOTEQUAL 0x0205
#define GL_GEQUAL 0x0206
#define GL_ALWAYS 0x0207
#define GL_ZERO 0
#define GL_ONE 1
#define GL_SRC_COLOR 0x0300
#define GL_ONE_MINUS_SRC_COLOR 0x0301
#define GL_SRC_ALPHA 0x0302
#define GL_ONE_MINUS_SRC_ALPHA 0x0303
#define GL_DST_ALPHA 0x0304
#define GL_ONE_MINUS_DST_ALPHA 0x0305
#define GL_DST_COLOR 0x0306
#define GL_ONE_MINUS_DST_COLOR 0x0307
#define GL_SRC_ALPHA_SATURATE 0x0308
#define GL_FUNC_ADD 0x8006
#define GL_BLEND_EQUATION 0x8009
#define GL_BLEND_EQUATION_RGB 0x8009
#define GL_BLEND_EQUATION_ALPHA 0x883D
#define GL_FUNC_SUBTRACT 0x800A
#define GL_FUNC_REVERSE_SUBTRACT 0x800B
#define GL_BLEND_DST_RGB 0x80C8
#define GL_BLEND_SRC_RGB 0x80C9
#define GL_BLEND_DST_ALPHA 0x80CA
#define GL_BLEND_SRC_ALPHA 0x80CB
#define GL_CONSTANT_COLOR 0x8001
#define GL_ONE_MINUS_CONSTANT_COLOR 0x8002
#define GL_CONSTANT_ALPHA 0x8003
#define GL_ONE_MINUS_CONSTANT_ALPHA 0x8004
#define GL_FRONT 0x0404
#define GL_BACK 0x0405
#define GL_FRONT_AND_BACK 0x0408
#define GL_FRONT_LEFT 0x0400
#define GL_INVALID_ENUM 0x0500
#define GL_INVALID_VALUE 0x0501
#define GL_INVALID_OPERATION 0x0502
#define GL_STACK_OVERFLOW 0x0503
#define GL_STACK_UNDERFLOW 0x0504
#define GL_OUT_OF_MEMORY 0x0505
#define GL_CULL_FACE 0x0B44
#define GL_LIGHTING 0x0B50
#define GL_LIGHT0 0x4000
#define GL_LIGHT1 0x4001
#define GL_LIGHT2 0x4002
#define GL_LIGHT3 0x4003
#define GL_LIGHT4 0x4004
#define GL_LIGHT5 0x4005
#define GL_LIGHT6 0x4006
#define GL_LIGHT7 0x4007
#define GL_BLEND 0x0BE2
#define GL_LINE_SMOOTH 0x0B20
#define GL_SCISSOR_TEST 0x0C11
#define GL_COLOR_MATERIAL 0x0B57
#define GL_FOG 0x0B60
#define GL_DEPTH_TEST 0x0B71
#define GL_STENCIL_TEST 0x0B90
#define GL_NORMALIZE 0x0BA1
#define GL_VIEWPORT 0x0BA2
#define GL_MODELVIEW 0x1700
#define GL_PROJECTION 0x1701
#define GL_TEXTURE 0x1702
#define GL_ALPHA 0x1906
#define GL_RGB 0x1907
#define GL_RGBA 0x1908
#define GL_LUMINANCE 0x1909
#define GL_LUMINANCE_ALPHA 0x190A
#define GL_UNSIGNED_BYTE 0x1401
#define GL_UNSIGNED_SHORT 0x1403
#define GL_UNSIGNED_INT 0x1405
#define GL_FLOAT 0x1406
#define GL_DOUBLE 0x140A
#define GL_NEAREST 0x2600
#define GL_LINEAR 0x2601
#define GL_NEAREST_MIPMAP_NEAREST 0x2700
#define GL_LINEAR_MIPMAP_NEAREST 0x2701
#define GL_NEAREST_MIPMAP_LINEAR 0x2702
#define GL_LINEAR_MIPMAP_LINEAR 0x2703
#define GL_TEXTURE_MAG_FILTER 0x2800
#define GL_TEXTURE_MIN_FILTER 0x2801
#define GL_TEXTURE_WRAP_S 0x2802
#define GL_TEXTURE_WRAP_T 0x2803
#define GL_REPEAT 0x2901
#define GL_CLAMP 0x2900
#define GL_CLAMP_TO_EDGE 0x812F
#define GL_TEXTURE_2D 0x0DE1
#define GL_TEXTURE_CUBE_MAP 0x8513
#define GL_TEXTURE_CUBE_MAP_POSITIVE_X 0x8515
#define GL_TEXTURE_BINDING_2D 0x8069
#define GL_PACK_ALIGNMENT 0x0D05
#define GL_UNPACK_ALIGNMENT 0x0CF5
#define GL_UNPACK_ROW_LENGTH 0x0CF2
#define GL_UNPACK_SKIP_PIXELS 0x0CF4
#define GL_UNPACK_SKIP_ROWS 0x0CF3
#define GL_TEXTURE0 0x84C0
#define GL_ACTIVE_TEXTURE 0x84E0
#define GL_MAX_TEXTURE_UNITS 0x84E2
#define GL_MAX_TEXTURE_SIZE 0x0D33
#define GL_TEXTURE_ENV 0x2300
#define GL_TEXTURE_ENV_MODE 0x2200
#define GL_MODULATE 0x2100
#define GL_DECAL 0x2101
#define GL_ADD 0x0104
#define GL_REPLACE 0x1E01
#define GL_VERTEX_ARRAY 0x8074
#define GL_NORMAL_ARRAY 0x8075
#define GL_COLOR_ARRAY 0x8076
#define GL_TEXTURE_COORD_ARRAY 0x8078
#define GL_ARRAY_BUFFER 0x8892
#define GL_ELEMENT_ARRAY_BUFFER 0x8893
#define GL_ARRAY_BUFFER_BINDING 0x8894
#define GL_ELEMENT_ARRAY_BUFFER_BINDING 0x8895
#define GL_STATIC_DRAW 0x88E4
#define GL_DYNAMIC_DRAW 0x88E8
#define GL_STREAM_DRAW 0x88E0
#define GL_PIXEL_UNPACK_BUFFER 0x88EC
#define GL_FRAGMENT_SHADER 0x8B30
#define GL_VERTEX_SHADER 0x8B31
#define GL_COMPILE_STATUS 0x8B81
#define GL_LINK_STATUS 0x8B82
#define GL_INFO_LOG_LENGTH 0x8B84
#define GL_ATTACHED_SHADERS 0x8B85
#define GL_ACTIVE_UNIFORMS 0x8B86
#define GL_CURRENT_PROGRAM 0x8B8D
#define GL_SHADING_LANGUAGE_VERSION 0x8B8C
#define GL_FRAMEBUFFER 0x8D40
#define GL_RENDERBUFFER 0x8D41
#define GL_FRAMEBUFFER_COMPLETE 0x8CD5
#define GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT 0x8CD6
#define GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT 0x8CD7
#define GL_FRAMEBUFFER_BINDING 0x8CA6
#define GL_COLOR_ATTACHMENT0 0x8CE0
#define GL_DEPTH_ATTACHMENT 0x8D00
#define GL_STENCIL_ATTACHMENT 0x8D20
#define GL_DEPTH_COMPONENT 0x1902
#define GL_DEPTH_COMPONENT24 0x81A6
#define GL_DEPTH_COMPONENT32F 0x8CAC
#define GL_MULTISAMPLE 0x809D
#define GL_SAMPLES 0x80A9
#define GL_BGRA 0x80E1
#define GL_RGBA8 0x8058
#define GL_RGBA16F 0x881A
#define GL_RGBA32F 0x8814
#define GL_RGB8 0x8051
#define GL_RED 0x1903
#define GL_R32UI 0x823E
#define GL_UNSIGNED_INT_24_8 0x84FA
#define GL_MAX_VERTEX_ATTRIBS 0x8869
#define GL_POINT_SPRITE 0x8861
#define GL_COORD_REPLACE 0x8862
#define GL_BLEND_COLOR 0x8005
EOF

cat > $STUB/AL/al.h <<'EOF'
#pragma once
typedef char ALboolean;
typedef char ALchar;
typedef int ALint;
typedef unsigned int ALuint;
typedef int ALenum;
typedef float ALfloat;
typedef double ALdouble;
typedef void ALvoid;
typedef long ALsizei;
typedef long long ALint64;
typedef unsigned long long ALuint64;
extern "C" {
void alGenSources(ALsizei, ALuint*);
void alDeleteSources(ALsizei, const ALuint*);
void alSourcePlay(ALuint);
void alSourcePause(ALuint);
void alSourceStop(ALuint);
void alSourceRewind(ALuint);
void alSourcef(ALuint, ALenum, ALfloat);
void alSource3f(ALuint, ALenum, ALfloat, ALfloat, ALfloat);
void alSourcei(ALuint, ALenum, ALint);
void alGetSourcei(ALuint, ALenum, ALint*);
void alGenBuffers(ALsizei, ALuint*);
void alDeleteBuffers(ALsizei, const ALuint*);
void alBufferData(ALuint, ALenum, const void*, ALsizei, ALsizei);
void alListenerf(ALenum, ALfloat);
void alGetString(ALenum);
}
EOF

cat > $STUB/AL/alc.h <<'EOF'
#pragma once
#include "al.h"
typedef void ALCdevice;
typedef void ALCcontext;
extern "C" {
ALCdevice* alcOpenDevice(const ALchar*);
void alcCloseDevice(ALCdevice*);
ALCcontext* alcCreateContext(ALCdevice*, const int*);
void alcDestroyContext(ALCcontext*);
int alcMakeContextCurrent(ALCcontext*);
void alcProcessContext(ALCcontext*);
void alcSuspendContext(ALCcontext*);
ALCdevice* alcGetContextsDevice(ALCcontext*);
}
EOF

echo "Qt stubs ready in /tmp/qt5 and /tmp/qtstub"
