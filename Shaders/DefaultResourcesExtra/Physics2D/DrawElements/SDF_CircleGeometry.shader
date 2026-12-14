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
// - Packed boolean flags (saves 8-9 bytes interpolators)
// - Half precision for colors and scalars
// - Early rejection of pixels beyond the stroke's outer edge
// - Hardware reciprocal operations
// - clip() instead of discard
// - Constant buffer for globals
// - Optimized blend function
// - Stroke width and anti-aliased edge derived per-pixel from fwidth() of the signed distance, keeping both a constant screen size even at shallow, foreshortened viewing angles
// - Quad grown per-instance by the stroke plus one pixel of AA, per local axis at that axis's own screen-pixel density, so no thickness or viewing angle clips the stroke at the quad edge

Shader "Hidden/Physics2D/SDF_CircleGeometry"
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

            bool isInteriorFill(int fillOptions) { return fillOptions & 1; }
            bool isOutlineFill(int fillOptions) { return fillOptions & 2; }
            bool isOrientationFill(int fillOptions) { return fillOptions & 4; }

            struct vertexInput
            {
                float4 vertex   : POSITION;
            };

            // Only the SDF position interpolates; per-instance values are flat (nointerpolation) so they cost no per-pixel interpolation.
            struct fragInput
            {
                float4 vertex                       : SV_POSITION;
                float2 position                     : TEXCOORD0;
                nointerpolation half4 color         : COLOR;
                nointerpolation uint flags          : TEXCOORD1;  // drawOutline (bit 0), drawOrientation (bit 1), drawInterior (bit 2)
            };

            struct circleGeometryElement
            {
                float4 transform;
                float radius;
                float depth;
                int fillOptions;
                float4 color;
            };

            // Use cbuffer for better constant packing
            cbuffer ShaderConstants
            {
                float thickness;
                float fillAlpha;
                int transform_plane;
            };

            StructuredBuffer<circleGeometryElement> element_buffer;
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

                const circleGeometryElement element = element_buffer[instance_id];
                
                // Unit quad corner, independent of the mesh's authored extents; the fragment position is written once the quad is grown below.
                const float2 unit_corner = sign(input.vertex.xy);

                // Fill flags.
                bool drawOutline = isOutlineFill(element.fillOptions);
                bool drawOrientation = isOrientationFill(element.fillOptions);
                bool drawInterior = isInteriorFill(element.fillOptions);
                
                // Pack flags into single uint
                output.flags = (drawOutline ? 0x1 : 0) | (drawOrientation ? 0x2 : 0) | (drawInterior ? 0x4 : 0);
                
                // Color; the interior fill color is derived in the fragment stage from this and the fill flags.
                output.color = half4(element.color);
                
                const float4 xf = element.transform;
                const float c = xf.z;
                const float s = xf.w;

                const float radius = element.radius;

                // Project the circle center: the per-axis pixel densities below need its screen position.
                const float2 screen_center = clipToScreenPixels(projectToClip(xf.xy, element.depth));

                // Screen-pixel density along each local axis, stepping one SDF unit: a shallow viewing angle foreshortens an axis, so covering the stroke's screen pixels there takes a larger margin in local units.
                // Perspective makes the near side of a shape denser than the far side, so sample both signed directions and keep the smaller density.
                const float2 step_x = float2(c, s) * radius;
                const float2 step_y = float2(-s, c) * radius;
                const float density_x = min(length(clipToScreenPixels(projectToClip(xf.xy + step_x, element.depth)) - screen_center), length(clipToScreenPixels(projectToClip(xf.xy - step_x, element.depth)) - screen_center));
                const float density_y = min(length(clipToScreenPixels(projectToClip(xf.xy + step_y, element.depth)) - screen_center), length(clipToScreenPixels(projectToClip(xf.xy - step_y, element.depth)) - screen_center));

                // Grow the quad by the stroke half-width plus a pixel of anti-aliasing, per axis at that axis's own pixel density; the density floor keeps the exactly-edge-on case finite.
                const float margin_pixels = max(0.5 * thickness, 0.5) + 1.0;
                const float2 margin = margin_pixels / max(float2(density_x, density_y), 1e-4);
                const float2 corner = unit_corner * (1.0 + margin);
                output.position = corner;

                // Transform the grown corner.
                const float2 p = corner * radius;
                const float2 p_rot = float2(c * p.x - s * p.y, s * p.x + c * p.y) + xf.xy;
                output.vertex = projectToClip(p_rot, element.depth);
                
                return output;
            }

            // Use hardware reciprocal
            float4 blend_colors(float4 front, float4 back)
            {
                const float3 c_src = front.rgb;
                const float alpha_src = front.a;
                const float3 c_dst = back.rgb;
                const float alpha_dst = back.a;

                float3 c_out = c_src * alpha_src + c_dst * alpha_dst * (1.0 - alpha_src);
                float alpha_out = alpha_src + alpha_dst * (1.0 - alpha_src);
                
                const float inv_alpha = rcp(alpha_out);
                c_out = c_out * inv_alpha;

                return float4(c_out, alpha_out);
            }           
            
            half4 frag(const fragInput input) : SV_Target
            {
                // Unpack flags
                const bool drawOutline = (input.flags & 0x1) != 0;
                const bool drawOrientation = (input.flags & 0x2) != 0;
                const bool drawInterior = (input.flags & 0x4) != 0;
                
                // Radius in unit quad.
                const float radius = 1.0;

                // Distance to axis line segment.
                const float2 w = input.position;

                const float dw = length(w);

                // One screen pixel expressed in distance-field units, measured along the distance gradient from the position's screen-space derivatives. This keeps the stroke width and its anti-aliased edge a constant screen size at any viewing angle. Differencing the distance itself (fwidth) would cancel to zero where a pixel quad straddles the fold of an abs()/min() distance, leaving gaps at the stroke centerline; the analytic gradient is immune to that.
                const float2 dpdx = ddx(w);
                const float2 dpdy = ddy(w);
                const float2 rim_gradient = w / max(dw, 1e-6);
                const float fw = max(abs(dot(dpdx, rim_gradient)) + abs(dot(dpdy, rim_gradient)), 1e-5);

                // Stroke half-width in screen pixels, floored at half a pixel so a hairline stays a solid pixel wide.
                const float halfwidth = max(0.5 * thickness, 0.5) * fw;

                // Reject pixels beyond the stroke's outer anti-aliased edge.
                clip(radius + halfwidth + fw - dw);

                // If filled, fill the interior with one pixel of anti-aliasing at the edge; the fill is the instance color, faded by fillAlpha when an outline distinguishes it.
                half4 interior = half4(0, 0, 0, 0);
                if (drawInterior)
                {
                    const half fill_alpha = drawOutline ? half(input.color.a * fillAlpha) : input.color.a;
                    interior = half4(input.color.rgb, fill_alpha * saturate((radius - dw) / fw + 0.5));
                }

                // Solid stroke core with one pixel of anti-aliasing at the stroke edge (a coverage approximation).
                half4 outline = half4(0, 0, 0, 0);
                if (drawOutline)
                {
                    // Union of circle and axis.
                    const float2 e = float2(radius, 0.0);
                    const float we = dot(w, e);

                    // Use hardware reciprocal
                    const float ee = dot(e, e);
                    const float inv_ee = rcp(ee);
                    const float t = clamp(we * inv_ee, 0.0, 1.0);
                    const float2 b = w - e * t;
                    const float da = length(b);
                    const float dc = abs(dw - radius);

                    // The rim distance falls off along the rim gradient, the axis distance along its own perpendicular; pick the winning distance and the pixel footprint along its gradient.
                    const float2 axis_gradient = b / max(da, 1e-6);
                    const float fw_axis = max(abs(dot(dpdx, axis_gradient)) + abs(dot(dpdy, axis_gradient)), 1e-5);
                    const bool axis_wins = drawOrientation && da < dc;
                    const float distance = axis_wins ? da : dc;
                    const float fw_outline = axis_wins ? fw_axis : fw;
                    const float halfwidth_outline = max(0.5 * thickness, 0.5) * fw_outline;

                    const half4 outline_color = input.color;
                    outline = half4(outline_color.rgb, outline_color.a * saturate((halfwidth_outline - distance) / fw_outline + 0.5));
                }

                return blend_colors(outline, interior);
            }
            
            ENDHLSL
        }
    }
}
