#ifndef BT_AJI_MACOS_FRAME_SHADERS_H
#define BT_AJI_MACOS_FRAME_SHADERS_H

// Compiled at runtime so the dylib has no separate metallib resource to locate.
// RGB stays in the source SDR transfer function, matching the model training
// domain. Chroma input is reconstructed with Catmull-Rom edge replication;
// output uses centered 2x2 box chroma, as advertised by its buffer attachments.
static const char kBtAjiFrameShaders[] = R"metal(
#include <metal_stdlib>
using namespace metal;

struct FrameParams {
  uint width;
  uint height;
  uint ten_bit;
  uint phase_pitch;
  float chroma_x;
  float chroma_y;
};

float4 cubic_weights(float t) {
  float t2 = t * t;
  float t3 = t2 * t;
  return 0.5f * float4(-t3 + 2*t2 - t, 3*t3 - 5*t2 + 2,
                      -3*t3 + 4*t2 + t, t3 - t2);
}

float2 chroma_at(texture2d<float, access::read> chroma, uint2 p,
                 constant FrameParams& f) {
  float2 point = (float2(p) - float2(f.chroma_x, f.chroma_y)) * 0.5f;
  int2 base = int2(floor(point));
  float4 wx = cubic_weights(point.x - float(base.x));
  float4 wy = cubic_weights(point.y - float(base.y));
  int2 maximum = int2(chroma.get_width(), chroma.get_height()) - 1;
  float2 value = 0;
  for (int row = 0; row < 4; ++row) {
    for (int col = 0; col < 4; ++col) {
      int2 at = clamp(base + int2(col - 1, row - 1), int2(0), maximum);
      value += chroma.read(uint2(at)).rg * wx[col] * wy[row];
    }
  }
  return value;
}

kernel void bt_yuv_to_rgb(texture2d<float, access::read> luma [[texture(0)]],
                          texture2d<float, access::read> chroma [[texture(1)]],
                          texture2d<half, access::write> rgb [[texture(2)]],
                          constant FrameParams& f [[buffer(1)]],
                          uint2 p [[thread_position_in_grid]]) {
  if (p.x >= f.width || p.y >= f.height) return;
  float multiplier = f.ten_bit ? 65535.0f : 255.0f;
  float container = f.ten_bit ? 256.0f : 1.0f;
  float y = (luma.read(p).r * multiplier - 16.0f * container) /
            (219.0f * container);
  float2 uv = (chroma_at(chroma, p, f) * multiplier - 128.0f * container) /
              (224.0f * container);
  float r = y + 1.5748f * uv.y;
  float b = y + 1.8556f * uv.x;
  float g = y - (0.0722f * 1.8556f * uv.x + 0.2126f * 1.5748f * uv.y) /
                  0.7152f;
  float3 value = clamp(float3(r, g, b), 0.0f, 1.0f);
  // NCHW channel planes are consecutive vertical bands, independent of
  // the IOSurface byte pitch. FP16 rounding matches the shared-buffer path.
  rgb.write(half4(half(value.r)), p);
  rgb.write(half4(half(value.g)), p + uint2(0, f.height));
  rgb.write(half4(half(value.b)), p + uint2(0, 2 * f.height));
}

float3 rgb_at(device const half* rgb, uint2 p, uint width, uint height) {
  uint plane = width * height;
  uint at = p.y * width + p.x;
  float3 value = float3(rgb[at], rgb[at + plane], rgb[at + 2 * plane]);
  return select(float3(0), clamp(value, 0.0f, 1.0f), isfinite(value));
}

float luma709(float3 rgb) { return dot(rgb, float3(0.2126f, 0.7152f, 0.0722f)); }

float store_y(float value, bool ten_bit) {
  float code = ten_bit ? floor(value * 876.0f + 64.0f + 0.5f) :
                          floor(value * 219.0f + 16.0f + 0.5f);
  return ten_bit ? clamp(code, 0.0f, 1023.0f) * 64.0f / 65535.0f :
                   clamp(code, 0.0f, 255.0f) / 255.0f;
}

float store_c(float value, bool ten_bit) {
  float code = ten_bit ? floor(value * 896.0f + 512.0f + 0.5f) :
                          floor(value * 224.0f + 128.0f + 0.5f);
  return ten_bit ? clamp(code, 0.0f, 1023.0f) * 64.0f / 65535.0f :
                   clamp(code, 0.0f, 255.0f) / 255.0f;
}

float3 rgb_at_texture(texture2d<half, access::read> rgb, uint2 p, uint height) {
  float3 value = float3(rgb.read(p).r,
                        rgb.read(p + uint2(0, height)).r,
                        rgb.read(p + uint2(0, 2 * height)).r);
  return select(float3(0), clamp(value, 0.0f, 1.0f), isfinite(value));
}

void write_yuv(float3 a, float3 b, float3 c, float3 d,
               constant FrameParams& f,
               texture2d<float, access::write> luma,
               texture2d<float, access::write> chroma, uint2 p) {
  uint2 origin = p * 2;
  luma.write(float4(store_y(luma709(a), f.ten_bit)), origin);
  luma.write(float4(store_y(luma709(b), f.ten_bit)), origin + uint2(1, 0));
  luma.write(float4(store_y(luma709(c), f.ten_bit)), origin + uint2(0, 1));
  luma.write(float4(store_y(luma709(d), f.ten_bit)), origin + uint2(1, 1));
  float3 average = (a + b + c + d) * 0.25f;
  float y = luma709(average);
  float cb = (average.b - y) / 1.8556f;
  float cr = (average.r - y) / 1.5748f;
  chroma.write(float4(store_c(cb, f.ten_bit), store_c(cr, f.ten_bit), 0, 0), p);
}

kernel void bt_rgb_to_yuv(texture2d<half, access::read> rgb [[texture(2)]],
                          constant FrameParams& f [[buffer(1)]],
                          texture2d<float, access::write> luma [[texture(0)]],
                          texture2d<float, access::write> chroma [[texture(1)]],
                          uint2 p [[thread_position_in_grid]]) {
  if (p.x >= f.width || p.y >= f.height) return;
  uint2 origin = p * 2;
  uint height = f.height * 2;
  float3 a = rgb_at_texture(rgb, origin, height);
  float3 b = rgb_at_texture(rgb, origin + uint2(1, 0), height);
  float3 c = rgb_at_texture(rgb, origin + uint2(0, 1), height);
  float3 d = rgb_at_texture(rgb, origin + uint2(1, 1), height);
  write_yuv(a, b, c, d, f, luma, chroma, p);
}

kernel void bt_rgb_to_yuv_staging(device const half* rgb [[buffer(0)]],
                          constant FrameParams& f [[buffer(1)]],
                          texture2d<float, access::write> luma [[texture(0)]],
                          texture2d<float, access::write> chroma [[texture(1)]],
                          uint2 p [[thread_position_in_grid]]) {
  if (p.x >= f.width || p.y >= f.height) return;
  uint2 origin = p * 2;
  uint width = f.width * 2;
  uint height = f.height * 2;
  float3 a = rgb_at(rgb, origin, width, height);
  float3 b = rgb_at(rgb, origin + uint2(1, 0), width, height);
  float3 c = rgb_at(rgb, origin + uint2(0, 1), width, height);
  float3 d = rgb_at(rgb, origin + uint2(1, 1), width, height);
  write_yuv(a, b, c, d, f, luma, chroma, p);
}

// One work item reconstructs a 4x4 CRD tile. Each 2x2 quadrant keeps the
// existing BT.709 rounding and chroma accumulation order.
kernel void bt_crd4_to_yuv(device const half* rgb [[buffer(0)]],
                           constant FrameParams& f [[buffer(1)]],
                           texture2d<float, access::write> luma [[texture(0)]],
                           texture2d<float, access::write> chroma [[texture(1)]],
                           uint2 p [[thread_position_in_grid]]) {
  if (p.x >= f.width / 2 || p.y >= f.height / 2) return;
  uint plane = f.phase_pitch * (f.height / 2);
  uint base = p.y * f.phase_pitch + p.x;
  #pragma unroll
  for (uint q = 0; q < 4; ++q) {
    uint2 quadrant = uint2(q & 1, q >> 1);
    uint first = base + (quadrant.x * 2 + quadrant.y * 8) * plane;
    float3 v[4];
    #pragma unroll
    for (uint k = 0; k < 4; ++k) {
      uint at = first + ((k & 1) + (k >> 1) * 4) * plane;
      float3 pixel = float3(rgb[at], rgb[at + 16 * plane], rgb[at + 32 * plane]);
      v[k] = select(float3(0), clamp(pixel, 0.0f, 1.0f), isfinite(pixel));
    }
    write_yuv(v[0], v[1], v[2], v[3], f, luma, chroma, p * 2 + quadrant);
  }
}
)metal";

#endif
