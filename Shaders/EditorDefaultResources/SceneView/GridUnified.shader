// Unity built-in shader source. Copyright (c) 2016 Unity Technologies. MIT license (see license.txt)

Shader "Hidden/SceneView/GridUnified"
{
Properties
{
    _GridPivot       ("Grid Pivot",        Vector) = (0,0,0,0)
    _InvGridRotation ("Inv Grid Rotation", Vector) = (0,0,0,1)
    _GridSize        ("Grid Size",         Vector) = (1,1,0,0)
    _GridColor       ("Grid Color",        Vector) = (0.5,0.5,0.5,0.4)
    _GridAxis        ("Grid Axis",         Float)  = 1
    _UseAxisColor    ("Use Axis Color",    Float)  = 0
    _AxisColor1      ("Axis Color 1",      Vector) = (1,0,0,1)
    _AxisColor2      ("Axis Color 2",      Vector) = (0,0,1,1)
}
SubShader
{
    Tags { "ForceSupported"="True" "Queue"="Transparent"
           "IgnoreProjector"="True" "RenderType"="Transparent" }
    Blend SrcAlpha OneMinusSrcAlpha, One OneMinusSrcAlpha
    ZWrite Off  Cull Off  Fog { Mode Off }
    Offset -1, -1
    Pass
    {
        CGPROGRAM
        #pragma vertex   vert
        #pragma fragment frag
        #pragma target 3.5

        #include "UnityCG.cginc"

        float3 _GridPivot;
        float4 _InvGridRotation;
        float2 _GridSize;
        float4 _GridColor;
        float  _GridAxis;
        float  _UseAxisColor;
        float4 _AxisColor1;
        float4 _AxisColor2;

        struct v2f
        {
            float4 pos      : SV_POSITION;
            float3 worldPos : TEXCOORD0;
        };

        // Rotate v by unit quaternion q (Rodrigues double-cross formula).
        float3 ApplyQuat(float4 q, float3 v)
        {
            float3 t = 2.0 * cross(q.xyz, v);
            return v + q.w * t + cross(q.xyz, t);
        }

        v2f vert(float4 vertex : POSITION)
        {
            v2f o;
            // Immediate-mode draws use the identity model matrix, so object == world space.
            o.pos      = UnityObjectToClipPos(vertex);
            o.worldPos = vertex.xyz;
            return o;
        }

        float4 frag(v2f i) : SV_Target
        {
            // _GridPivot is in local space (C# passes Inverse(rotation) * worldPosition).
            float3 local = ApplyQuat(_InvGridRotation, i.worldPos) - _GridPivot;

            // Y axis (1): _GridSize packs (grid.z, grid.x), so use local.zx not local.xz.
            int axis = (int)_GridAxis;
            float2 gridPos = axis == 0 ? local.yz
                           : axis == 1 ? local.zx
                           :             local.xy;

            // Cone cutoff: discard fragments outside a cone whose tip is the camera and whose axis is
            // the camera-to-grid-plane projection direction. Skipped in ortho: dot(toCamera, worldNormal)
            // is constant across the plane there and hits exactly 0 when looking edge-on (Front/Side/Top),
            // which would clip the entire grid.
            float3 localNormal = axis == 0 ? float3(1, 0, 0) : axis == 1 ? float3(0, 1, 0) : float3(0, 0, 1);
            float3 worldNormal = ApplyQuat(float4(-_InvGridRotation.xyz, _InvGridRotation.w), localNormal);
            float  coneFade    = 1.0;
            if (unity_OrthoParams.w <= 0.5)
            {
                float3 toCamera = _WorldSpaceCameraPos.xyz - i.worldPos;
                float  coneDot  = abs(dot(toCamera, worldNormal)) / length(toCamera);
                coneFade = saturate((coneDot - 0.02) / 0.02); // [0.02,0.04] -> [0,1]
                clip(coneDot - 0.02);
            }

            // fadeCoeff is cellSize = 5*step / (tan(halfFOV_V)*sqrt(2*aspect)), using that
            // UNITY_MATRIX_P._m11 = cot(halfFOV_V) for perspective, 1/orthoSize for ortho.
            // fadeDepth divides by view depth for perspective only (unity_OrthoParams.w == 0).
            float  viewZ     = max(-dot(UNITY_MATRIX_V[2], float4(i.worldPos, 1.0)), 1e-5);
            float  cotFovV   = max(abs(UNITY_MATRIX_P._m11), 1e-5);
            float  fadeCoeff = (5.0 / sqrt(2.0)) * sqrt(cotFovV * max(abs(UNITY_MATRIX_P._m00), 1e-5));
            float  fadeDepth = unity_OrthoParams.w > 0.5 ? 1.0 : viewZ;

            // Derive uvDeriv from ddx/ddy(local) rather than fwidth(uv): fwidth(uv) steps discontinuously
            // across the quad's triangle seam and loses precision at large UV values, since it divides by
            // stepSize before differentiating. ApplyQuat is linear, so differentiating `local` directly
            // (instead of worldPos, then rotating) is equivalent and skips a per-fragment rotation.
            float3 dLX = ddx(local);
            float3 dLY = ddy(local);
            float2 dGX = axis == 0 ? dLX.yz : axis == 1 ? dLX.zx : dLX.xy;
            float2 dGY = axis == 0 ? dLY.yz : axis == 1 ? dLY.zx : dLY.xy;
            float2 uvDerivBase = abs(dGX) + abs(dGY);
            const int   kLevelCount = 4;
            const float kLevelScale = 10.0;

            float lineAlpha = 0.0;

            // Line half-width cap in UV space, so grazing angles fade thin lines instead of
            // widening them into solid bands.
            const float kMaxLineWidthUV = 0.05;

            [unroll]
            for (int s = 0; s < kLevelCount; s++)
            {
                float2 stepSize = _GridSize * pow(kLevelScale, (float)s);
                float2 uv       = gridPos / stepSize;
                float2 uvDeriv  = uvDerivBase / stepSize;

                float  fadeMult = pow(2.0, 0.0 - 2.0 * (float)s / (float)(kLevelCount - 1));
                float2 distFade = saturate(fadeCoeff * stepSize * fadeMult / fadeDepth - 0.1);

                // Distance from the nearest grid line: 0 = on a line, 0.5 = midway between.
                float2 dist = 0.5 - abs(frac(uv) - 0.5);

                // Anti-aliased line with capped width. At grazing angles uvDeriv grows large
                // (one pixel covers many cells); capping it keeps lines visually thin and
                // scales alpha down so they fade rather than merging into a solid band.
                float2 uvDerivCapped = min(uvDeriv, kMaxLineWidthUV);
                float2 lv = saturate(1.0 - dist / max(uvDerivCapped, 1e-5))
                          * (uvDerivCapped / max(uvDeriv, 1e-5));
                lineAlpha = max(lineAlpha, max(lv.x * distFade.x, lv.y * distFade.y));
            }

            float4 col = float4(_GridColor.rgb, lineAlpha * _GridColor.a * coneFade);

            if (_UseAxisColor > 0.5)
            {
                // 1-pixel-wide coverage for the lines at gridPos.x = 0 (_AxisColor1) and gridPos.y = 0
                // (_AxisColor2); which world axis each maps to depends on the grid plane (set by C# per gridID).
                float2 axisHalfPx = 0.5 * uvDerivBase;
                float2 axisLv = saturate(0.5 + (axisHalfPx - abs(gridPos)) / max(uvDerivBase, 1e-5));

                // Fades (grid + cone) apply only to alpha, not RGB, so axis colors aren't desaturated.
                // Composite axis2 then axis1 so axis1 wins at the intersection.
                float a2 = axisLv.y * _AxisColor2.a;
                col.rgb = lerp(col.rgb, _AxisColor2.rgb, a2);
                col.a   = max(col.a, a2 * coneFade * _GridColor.a);

                float a1 = axisLv.x * _AxisColor1.a;
                col.rgb = lerp(col.rgb, _AxisColor1.rgb, a1);
                col.a   = max(col.a, a1 * coneFade * _GridColor.a);
            }

            return col;
        }
        ENDCG
    }
}
}
