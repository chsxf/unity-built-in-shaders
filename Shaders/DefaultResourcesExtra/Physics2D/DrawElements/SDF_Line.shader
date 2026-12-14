// Unity built-in shader source. Copyright (c) 2016 Unity Technologies. MIT license (see license.txt)

// MIT License
// Copyright (c) 2022 Erin Catto
// 
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
// 
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
// 
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
// 
// The above notice is included due to a significant portion of the following shader code
// coming from Box2D.
//
// Key improvements:
// - Half precision for colors and scalars
// - Early rejection of pixels beyond the stroke's outer edge
// - Hardware reciprocal operations
// - Precomputed constant values
// - clip() instead of discard
// - Constant buffer for globals
// - Simplified distance calculation
// - Stroke width and anti-aliased edge derived per-pixel from fwidth() of the signed distance, keeping both a constant screen size even at shallow, foreshortened viewing angles
// - Quad grown per-instance by the stroke plus one pixel of AA, per local axis at that axis's own screen-pixel density, so no thickness or viewing angle clips the stroke at the quad edge
// - Quad short axis sized to the stroke itself rather than a fixed fraction of the line length, cutting wasted fragments on long lines

Shader "Hidden/Physics2D/SDF_Line"
{
    Properties
    {
    }
    SubShader
    {
        Tags { "RenderType"="Transparent" "Queue"="Transparent" }
        LOD 100
            Blend SrcAlpha OneMinusSrcAlpha
            ZTest Always
            ZWrite Off
            Cull Off

        Pass
        {
            HLSLPROGRAM
            
            #pragma vertex vert
            #pragma fragment frag
            #pragma multi_compile_instancing

            #include "UnityCG.cginc"
            #define UNITY_INDIRECT_DRAW_ARGS IndirectDrawIndexedArgs
            #include "UnityIndirect.cginc"

            // Swizzle for Transform Plane:
            // 0 = XY plane with Z rotation.
            // 1 = XZ plane with Y rotation.
            // 2 = ZY plane with X rotation.
            // 3 = Custom Plane.
            float4 transformPlaneSwizzle(float4 input, int transform_plane)
            {
                if (transform_plane == 0)
                    return input.xyzw;

                if (transform_plane == 1)
                    return input.xzyw;

                return input.zyxw;
            }

            struct vertexInput
            {
                float4 vertex   : POSITION;
            };
            
            // The fragment works in the line's local (un-rotated) units: position is the local offset, half_length the segment half-length.
            struct fragInput
            {
                float4 vertex                       : SV_POSITION;
                float2 position                     : TEXCOORD0;
                nointerpolation half4 color         : COLOR;
                nointerpolation float half_length   : TEXCOORD1;
            };

            struct lineElement
            {
                float4 transform;
                float length;
                float depth;
                float4 color;
            };

            // Use cbuffer for better constant packing
            cbuffer ShaderConstants
            {
                float thickness;
                int transform_plane;
            };

            StructuredBuffer<lineElement> element_buffer;
            float4x4 transform_plane_matrix;

            // Projects a point in the element's 2D plane space through the active transform plane to clip space.
            float4 projectToClip(float2 p, float depth)
            {
                float4 transformed = float4(p, depth, 1.0);
                if (transform_plane == 3)
                    transformed = mul(transform_plane_matrix, transformed);
                else
                    transformed = transformPlaneSwizzle(transformed, transform_plane);

                return UnityObjectToClipPos(transformed);
            }

            // Screen position in pixels of a clip-space position.
            float2 clipToScreenPixels(float4 clip_pos)
            {
                return (clip_pos.xy / clip_pos.w) * (_ScreenParams.xy * 0.5);
            }
            
            fragInput vert(const vertexInput input, const uint instance_id: SV_InstanceID)
            {
                fragInput output;

                const lineElement element = element_buffer[instance_id];

                // Color.
                output.color = half4(element.color);

                const float half_length = 0.5 * element.length;
                output.half_length = half_length;

                const float4 xf = element.transform;
                const float c = xf.z;
                const float s = xf.w;

                // Unit quad corner, independent of the mesh's authored extents.
                const float2 unit_corner = sign(input.vertex.xy);

                // Project the line center: the per-axis pixel densities below need its screen position.
                const float2 screen_center = clipToScreenPixels(projectToClip(xf.xy, element.depth));

                // Screen-pixel density along each local axis, stepping the half-length: a shallow viewing angle foreshortens an axis, so covering the stroke's screen pixels there takes a larger margin in local units.
                // Perspective makes the near side of a shape denser than the far side, so sample both signed directions and keep the smaller density.
                const float axis_step = max(half_length, 1e-5);
                const float2 step_x = float2(c, s) * axis_step;
                const float2 step_y = float2(-s, c) * axis_step;
                const float density_x = min(length(clipToScreenPixels(projectToClip(xf.xy + step_x, element.depth)) - screen_center), length(clipToScreenPixels(projectToClip(xf.xy - step_x, element.depth)) - screen_center)) / axis_step;
                const float density_y = min(length(clipToScreenPixels(projectToClip(xf.xy + step_y, element.depth)) - screen_center), length(clipToScreenPixels(projectToClip(xf.xy - step_y, element.depth)) - screen_center)) / axis_step;

                // Quad sized to the stroke half-width plus a pixel of anti-aliasing, per axis at that axis's own pixel density: the long axis spans the segment and its caps, the short axis just the stroke. The density floor keeps the exactly-edge-on case finite.
                const float margin_pixels = max(0.5 * thickness, 0.5) + 1.0;
                const float2 margin = margin_pixels / max(float2(density_x, density_y), 1e-4);
                const float2 corner = unit_corner * float2(half_length + margin.x, margin.y);
                output.position = corner;

                const float2 p_rot = float2(c * corner.x - s * corner.y, s * corner.x + c * corner.y) + xf.xy;
                output.vertex = projectToClip(p_rot, element.depth);

                return output;
            }
            
            half4 frag(const fragInput input) : SV_Target
            {
                // Distance to the segment lying on the local x axis.
                const float x = clamp(input.position.x, -input.half_length, input.half_length);
                const float2 b = input.position - float2(x, 0.0);
                const float d = length(b);

                // One screen pixel expressed in distance-field units, measured along the distance gradient from the position's screen-space derivatives. This keeps the stroke width and its anti-aliased edge a constant screen size at any viewing angle. Differencing the distance itself (fwidth) would cancel to zero where a pixel quad straddles the fold at the segment itself, leaving gaps along the stroke; the analytic gradient is immune to that.
                const float2 gradient = b / max(d, 1e-6);
                const float fw = max(abs(dot(ddx(input.position), gradient)) + abs(dot(ddy(input.position), gradient)), 1e-5);

                // Stroke half-width in screen pixels, floored at half a pixel so a hairline stays a solid pixel wide.
                const float halfwidth = max(0.5 * thickness, 0.5) * fw;

                // Reject pixels beyond the stroke's outer anti-aliased edge.
                clip(halfwidth + fw - d);

                // Solid stroke core with one pixel of anti-aliasing at the stroke edge (a coverage approximation).
                const half4 color = input.color;
                return half4(color.rgb, color.a * saturate((halfwidth - d) / fw + 0.5));
            }

            ENDHLSL
        }
    }
}
