#!/bin/bash
# Tools/build_tflite.sh - build TensorFlow Lite v2.19.0 (static lib,
# XNNPACK on) for the mocap video converter, from GitHub sources only
# (gitlab/googleapis TLS-fail in this sandbox).
#
# ~20 min. Outputs in /tmp/build-tflite:
#   libtensorflow-lite.a, libxnnpack-delegate.a, pthreadpool/, _deps/*
# (wipe /tmp/build-tflite rebuilds it; the override sources in
# /tmp/*-src survive)
set -e
cd /tmp

pip install --break-system-packages -q cmake

# TensorFlow v2.19.0 (extract the full tensorflow/ + third_party/ tree)
[ -d /tmp/tensorflow-2.19.0 ] || {
  curl -sL -o tf.tar.gz https://codeload.github.com/tensorflow/tensorflow/tar.gz/refs/tags/v2.19.0
  tar xzf tf.tar.gz
}

# FetchContent overrides (must live OUTSIDE the build dir)
[ -d /tmp/eigen-src ] || {
  curl -sL -o eigen.tar.gz https://codeload.github.com/eigen-mirror/eigen/tar.gz/refs/tags/3.4.0
  mkdir -p eigen-src && tar xzf eigen.tar.gz -C eigen-src --strip-components=1
}
[ -d /tmp/fft2d-src ] || {
  curl -sL -o fft2d.tar.gz https://codeload.github.com/petewarden/OouraFFT/tar.gz/refs/tags/v1.0
  mkdir -p fft2d-src && tar xzf fft2d.tar.gz -C fft2d-src --strip-components=1
}
[ -d /tmp/neon2sse-src ] || {
  curl -sL -o neon2sse.tar.gz https://codeload.github.com/intel/ARM_NEON_2_x86_SSE/tar.gz/a15b489e1222b2087007546b4912e21293ea86ff
  mkdir -p neon2sse-src && tar xzf neon2sse.tar.gz -C neon2sse-src --strip-components=1
}
[ -d /tmp/ml_dtypes-src ] || {
  git clone -q https://github.com/jax-ml/ml_dtypes ml_dtypes-src
  cd ml_dtypes-src && git checkout -q 00d98cd92ade342fef589c0470379abb27baebe9 && cd ..
}

cmake -S tensorflow-2.19.0/tensorflow/lite -B build-tflite \
  -DCMAKE_BUILD_TYPE=Release \
  -DTFLITE_ENABLE_XNNPACK=ON -DTFLITE_ENABLE_NNAPI=OFF -DTFLITE_ENABLE_GPU=OFF \
  -DFETCHCONTENT_SOURCE_DIR_EIGEN=/tmp/eigen-src \
  -DFETCHCONTENT_SOURCE_DIR_FFT2D=/tmp/fft2d-src \
  -DFETCHCONTENT_SOURCE_DIR_NEON2SSE=/tmp/neon2sse-src \
  -DFETCHCONTENT_SOURCE_DIR_ML_DTYPES=/tmp/ml_dtypes-src \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5
cmake --build build-tflite -j "$(nproc)"
echo "TFLITE BUILD DONE"
