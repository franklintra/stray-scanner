//
//  Shaders.metal
//  Stray Scanner
//
//  Created by Kenneth Blomqvist on 11/28/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

#include <metal_stdlib>
#import "ShaderTypes.h"

using namespace metal;

constant float MinDepth = 0.05;
constant float InvMaxDepth = 1.0 / 10.0;
constant float InvE3 = 1.0 / (M_E_F * M_E_F * M_E_F);

struct VertexIn {
    float2 vertexCoordinates [[attribute(0)]]; // Position index 0.
    float2 textureCoordinates [[attribute(1)]]; // Texture coordinate index 1.
};

struct VertexOut {
    float4 vertexCoordinate [[position]];
    float2 textureCoordinate;
};

struct ImageColorOut {
    float4 color;
    float2 textureCoordinate;
};

vertex VertexOut drawRectangle(const device VertexIn* vertexIn[[ buffer(0) ]],
    uint vertexIndex [[ vertex_id ]]) {
    VertexOut out;
    VertexIn v = vertexIn[vertexIndex];
    out.vertexCoordinate = float4(v.vertexCoordinates, 0.0, 1.0);
    out.textureCoordinate = v.textureCoordinates;
    return out;
}

static half4 cameraColor(texture2d<float, access::sample> textureY,
                         texture2d<float, access::sample> textureCbCr,
                         float2 textureCoordinate) {
    constexpr sampler colorSampler(address::clamp_to_edge, filter::linear);

    half4 ycbcr = half4(half(textureY.sample(colorSampler, textureCoordinate).r),
                        half2(textureCbCr.sample(colorSampler, textureCoordinate).rg), 1.0);

    const half4x4 ycbcrToRGBTransform = half4x4(
        half4(+1.0000f, +1.0000f, +1.0000f, +0.0000f),
        half4(+0.0000f, -0.3441f, +1.7720f, +0.0000f),
        half4(+1.4020f, -0.7141f, +0.0000f, +0.0000f),
        half4(-0.7010f, +0.5291f, -0.8860f, +1.0000f)
    );

    return ycbcrToRGBTransform * ycbcr;
}

fragment half4 displayTexture(VertexOut in [[stage_in]],
                            texture2d<float, access::sample> capturedImageTextureY [[ texture(kTextureIndexY) ]],
                            texture2d<float, access::sample> capturedImageTextureCbCr [[ texture(kTextureIndexCbCr) ]]) {
    return cameraColor(capturedImageTextureY, capturedImageTextureCbCr, in.textureCoordinate);
}

fragment half4 depthFragment(VertexOut in [[stage_in]], depth2d<float, access::sample> depthFrame [[ texture(0) ]]) {
    constexpr sampler depthSampler(address::clamp_to_edge, filter::bicubic);
    float depth = depthFrame.sample(depthSampler, in.textureCoordinate);

    depth = max(depth - MinDepth, 0.0);
    depth = min(depth * InvMaxDepth, M_E_F - InvE3);
    half clamped = 0.1 + (1.0 - (log(InvE3 + depth) + 3.0) / 4.0) * 0.8;
    return half4(clamped, clamped, clamped, 1.0);
}

// The coverage overlay. Same layout as OverlayUniforms in CoverageRenderer.swift.
struct OverlayUniforms {
    float2 viewportSize;
    float pixelsPerPoint;
};

struct MeshVertexOut {
    float4 position [[position]];
    float state;
    float3 barycentric;
};

// The screen shows the landscape image turned to portrait, as in drawRectangle.
static half3 cameraBehind(float4 position,
                          constant OverlayUniforms& uniforms,
                          texture2d<float, access::sample> textureY,
                          texture2d<float, access::sample> textureCbCr) {
    float2 screen = position.xy / uniforms.viewportSize;
    return cameraColor(textureY, textureCbCr, float2(screen.y, 1.0 - screen.x)).rgb;
}

// Not scanned: a dark veil with strong diagonal stripes.
static half3 hatched(half3 camera, float2 pixel, float pixelsPerPoint) {
    const float spacing = 11.0;
    const float halfWidth = 1.75;
    float2 point = pixel / pixelsPerPoint;
    float across = fract((point.x + point.y) * M_SQRT1_2_F / spacing) * spacing;
    float distance = abs(across - spacing * 0.5);
    half stripe = half(saturate((halfWidth - distance) * pixelsPerPoint + 0.5));
    half3 veil = camera * 0.55h;
    return mix(veil, half3(1.0h), stripe * 0.75h);
}

// Partly scanned: an amber tint with small dots.
static half3 dotted(half3 camera, float2 pixel, float pixelsPerPoint) {
    const float spacing = 12.0;
    const float radius = 1.5;
    float2 point = pixel / pixelsPerPoint;
    float distance = length((fract(point / spacing) - 0.5) * spacing);
    half dotCoverage = half(saturate((radius - distance) * pixelsPerPoint + 0.5));
    half3 tint = mix(camera, half3(1.0h, 0.68h, 0.0h), 0.38h);
    return mix(tint, half3(1.0h, 0.9h, 0.55h), dotCoverage * 0.9h);
}

// Complete: the camera image with thin lines along the triangles.
static half3 outlined(half3 camera, float3 barycentric, float pixelsPerPoint) {
    float3 change = max(fwidth(barycentric), 1e-5);
    float3 pixels = barycentric / change;
    float nearest = min(pixels.x, min(pixels.y, pixels.z));
    half line = half(saturate(0.35 * pixelsPerPoint + 0.5 - nearest));
    // Far triangles are so small that their lines would fill them.
    float largestChange = max(change.x, max(change.y, change.z));
    half fade = half(saturate(1.5 - largestChange * 6.0));
    return mix(camera, half3(0.0h, 0.55h, 0.5h), line * fade * 0.45h);
}

fragment half4 coverageBackground(VertexOut in [[stage_in]],
                                  constant OverlayUniforms& uniforms [[ buffer(0) ]],
                                  texture2d<float, access::sample> textureY [[ texture(kTextureIndexY) ]],
                                  texture2d<float, access::sample> textureCbCr [[ texture(kTextureIndexCbCr) ]]) {
    half3 camera = cameraBehind(in.vertexCoordinate, uniforms, textureY, textureCbCr);
    return half4(hatched(camera, in.vertexCoordinate.xy, uniforms.pixelsPerPoint), 1.0h);
}

vertex MeshVertexOut coverageMeshVertex(uint vertexIndex [[ vertex_id ]],
                                        const device float4* vertices [[ buffer(0) ]],
                                        const device uint* indices [[ buffer(1) ]],
                                        constant float4x4& modelViewProjection [[ buffer(2) ]]) {
    float4 positionAndState = vertices[indices[vertexIndex]];
    uint corner = vertexIndex % 3;
    MeshVertexOut out;
    out.position = modelViewProjection * float4(positionAndState.xyz, 1.0);
    out.state = positionAndState.w;
    out.barycentric = float3(corner == 0 ? 1.0 : 0.0, corner == 1 ? 1.0 : 0.0, corner == 2 ? 1.0 : 0.0);
    return out;
}

fragment half4 coverageMesh(MeshVertexOut in [[stage_in]],
                            bool isFrontFacing [[ front_facing ]],
                            constant OverlayUniforms& uniforms [[ buffer(0) ]],
                            texture2d<float, access::sample> textureY [[ texture(kTextureIndexY) ]],
                            texture2d<float, access::sample> textureCbCr [[ texture(kTextureIndexCbCr) ]]) {
    half3 camera = cameraBehind(in.position, uniforms, textureY, textureCbCr);
    // Before the branches, because it uses derivatives.
    half3 complete = outlined(camera, in.barycentric, uniforms.pixelsPerPoint);
    half3 color;
    // The back of a surface is not scanned: this is a wall seen from the next room.
    if (!isFrontFacing || in.state < 0.5) {
        color = hatched(camera, in.position.xy, uniforms.pixelsPerPoint);
    } else if (in.state < 1.5) {
        color = dotted(camera, in.position.xy, uniforms.pixelsPerPoint);
    } else {
        color = complete;
    }
    return half4(color, 1.0h);
}
