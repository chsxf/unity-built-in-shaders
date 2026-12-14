// Unity built-in shader source. Copyright (c) 2016 Unity Technologies. MIT license (see license.txt)

#ifndef UNITY_UIE_FILTER_INCLUDED
#define UNITY_UIE_FILTER_INCLUDED

// Doesn't depend on UnityCG.cginc: Shader Graph filters include this file in SRP shaders too

struct FilterVertexInput
{
    float4 vertex : POSITION;
    float2 uv : TEXCOORD0;
    half2 rectIndex : TEXCOORD1;
    UNITY_VERTEX_INPUT_INSTANCE_ID // The instancing macros also read it in stereo instancing variants
};

uint GetFilterRectIndex(FilterVertexInput v)
{
    return (uint)(v.rectIndex.x + 0.5f);
}

// The renderer sets these for every quad: per instance in the INSTANCING_ON variant, as uniforms otherwise. They can
// change in any version, so shaders read them only through the functions below, after UNITY_SETUP_INSTANCE_ID.
UNITY_INSTANCING_BUFFER_START(UIEFilter)
    UNITY_DEFINE_INSTANCED_PROP(float4, _UIE_DestRect)       // Normalized target coordinates, y down: xMin, yMin, xMax, yMax
    UNITY_DEFINE_INSTANCED_PROP(float4, _UIE_SourceUVRect)   // The UVs interpolated across the destination: xMin, yMin, xMax, yMax
    UNITY_DEFINE_INSTANCED_PROP(float4, _UIE_SourceReadRect) // The source texels the pass may read: xMin, yMin, xMax, yMax
    UNITY_DEFINE_INSTANCED_PROP(float4, _UIE_InputScaleOffset)
    UNITY_DEFINE_INSTANCED_PROP(float4, _UIE_InputUVRect)
    UNITY_DEFINE_INSTANCED_PROP(float, _UIE_OutputLinear)
UNITY_INSTANCING_BUFFER_END(UIEFilter)

bool UIEFilterOutputsLinear()
{
    return UNITY_ACCESS_INSTANCED_PROP(UIEFilter, _UIE_OutputLinear) != 0;
}

// The UV transform and clamp rect of the pass's required input (e.g. "Source")
float4 UIEGetFilterInputScaleOffset() { return UNITY_ACCESS_INSTANCED_PROP(UIEFilter, _UIE_InputScaleOffset); }
float4 UIEGetFilterInputUVRect() { return UNITY_ACCESS_INSTANCED_PROP(UIEFilter, _UIE_InputUVRect); }

// Clamps a source UV to the texels the pass may read. The source can be a region of a larger texture: never rely on the
// texture's wrap mode to clamp at the edges of the content. texelSize is the source's, such as _MainTex_TexelSize.
float2 UIEClampToFilterSource(float2 uv, float4 texelSize)
{
    float4 r = UNITY_ACCESS_INSTANCED_PROP(UIEFilter, _UIE_SourceReadRect);
    float2 halfTexel = 0.5 * texelSize.xy;
    return clamp(uv, r.xy + halfTexel, r.zw - halfTexel);
}

#if defined(UNITY_INSTANCING_ENABLED)

// Each instance is one quad, drawn without vertex buffers
struct UIEFilterAppData
{
    uint vertexID : SV_VertexID;
    UNITY_VERTEX_INPUT_INSTANCE_ID
};

// The source UV rect as (x, y, width, height). The index is only read without instancing.
float4 GetFilterUVRect(uint index)
{
    float4 r = UNITY_ACCESS_INSTANCED_PROP(UIEFilter, _UIE_SourceUVRect);
    return float4(r.xy, r.zw - r.xy);
}

#else

uniform float4 unity_uie_UVRect[1];

float4 GetFilterUVRect(uint index)
{
    return unity_uie_UVRect[index];
}

typedef FilterVertexInput UIEFilterAppData;

#endif // UNITY_INSTANCING_ENABLED

struct UIEFilterVertex
{
    float4 position;
    float2 uv;
};

// Also runs UNITY_SETUP_INSTANCE_ID, so that the vertex shader can read instanced properties afterwards
UIEFilterVertex UIEGetFilterVertex(UIEFilterAppData v)
{
    UNITY_SETUP_INSTANCE_ID(v);
    UIEFilterVertex o;
#if defined(UNITY_INSTANCING_ENABLED)
    // Two triangles per quad. Corner y = 0 is the bottom of the destination rect, where the source UV is yMin.
    // The destination rect is normalized to the target (y down); the renderer sets the matching projection.
    uint corner = v.vertexID;
    float2 c = float2(corner >= 2 && corner <= 4 ? 1 : 0, corner >= 1 && corner <= 3 ? 1 : 0);

    float4 dest = UNITY_ACCESS_INSTANCED_PROP(UIEFilter, _UIE_DestRect);
    float4 source = UNITY_ACCESS_INSTANCED_PROP(UIEFilter, _UIE_SourceUVRect);
    float2 position = float2(lerp(dest.x, dest.z, c.x), lerp(dest.w, dest.y, c.y));

    o.position = mul(UNITY_MATRIX_VP, float4(position, 0, 1));
    o.uv = lerp(source.xy, source.zw, c);
#else
    o.position = mul(UNITY_MATRIX_VP, mul(unity_ObjectToWorld, float4(v.vertex.xyz, 1)));
    o.uv = v.uv;
#endif
    return o;
}

#endif // UNITY_UIE_FILTER_INCLUDED
