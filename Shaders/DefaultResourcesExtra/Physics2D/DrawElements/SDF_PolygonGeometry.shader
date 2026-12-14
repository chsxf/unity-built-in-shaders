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
// - Loop unrolling for better GPU performance
// - Reduced interpolator usage (84 bytes -> 52 bytes)
// - Use of rcp() for hardware reciprocal
// - Half precision where appropriate
// - Eliminated redundant array copies
// - Better branching with early exit
// - Packed boolean flags
// - Stroke width and anti-aliased edge derived per-pixel from fwidth() of the signed distance, keeping both a constant screen size even at shallow, foreshortened viewing angles
// - Quad grown per-instance by the stroke plus one pixel of AA, per local axis at that axis's own screen-pixel density, so no thickness or viewing angle clips the stroke at the quad edge
// - Quad sized per axis to the polygon's own reach, cutting wasted fragments on elongated polygons

Shader "Hidden/Physics2D/SDF_PolygonGeometry"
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

            // The fragment reads its element straight from the buffer via the flat instance index, so only the SDF position crosses the stages.
            // The position is in the element's local space, the same space the buffer points are in.
            struct fragInput
            {
                float4 vertex                       : SV_POSITION;
                float2 position                     : TEXCOORD0;
                // A plain TEXCOORD semantic and the instance_index name: instance/INSTANCE is a reserved word in PSSL (PlayStation) in both positions.
                nointerpolation uint instance_index : TEXCOORD1;
            };

            struct polygonGeometryElement
            {
                float4 transform;
                float4 points01;
                float4 points23;
                float4 points45;
                float4 points67;
                int pointCount;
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

            StructuredBuffer<polygonGeometryElement> element_buffer;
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

                const polygonGeometryElement element = element_buffer[instance_id];
                
                // Unit quad corner, independent of the mesh's authored extents; the fragment position is written once the quad is grown below.
                const float2 unit_corner = sign(input.vertex.xy);

                // The fragment reads the element's colors, fill options and points from the buffer itself.
                output.instance_index = instance_id;

                const float radius = element.radius;
                const int pointCount = element.pointCount;
                
                // Direct load without intermediate array
                float2 points[8];
                points[0] = element.points01.xy;
                points[1] = element.points01.zw;
                points[2] = element.points23.xy;
                points[3] = element.points23.zw;
                points[4] = element.points45.xy;
                points[5] = element.points45.zw;
                points[6] = element.points67.xy;
                points[7] = element.points67.zw;

                // Unrolled AABB computation
                float2 lower = points[0];
                float2 upper = points[0];
                
                [unroll]
                for (int index1 = 1; index1 < 8; ++index1)
                {
                    if (index1 >= pointCount) break;
                    lower = min(lower, points[index1]);
                    upper = max(upper, points[index1]);
                }

                const float2 center = 0.5 * (lower + upper);
                const float2 width = upper - lower;

                // Scale up and transform quad to fit polygon.
                const float4 xf = element.transform;
                const float c = xf.z;
                const float s = xf.w;

                // Project the polygon center: the per-axis pixel densities below need its screen position.
                const float2 world_center = float2((c * center.x - s * center.y) + xf.x, (s * center.x + c * center.y) + xf.y);
                const float2 screen_center = clipToScreenPixels(projectToClip(world_center, element.depth));

                // Screen-pixel density along each local axis, stepping the polygon's own half-extent: a shallow viewing angle foreshortens an axis, so covering the stroke's screen pixels there takes a larger margin in local units.
                // Perspective makes the near side of a shape denser than the far side, so sample both signed directions and keep the smaller density.
                const float2 half_extent = 0.5 * width + radius;
                const float2 axis_step = max(half_extent, 1e-5);
                const float2 step_x = float2(c, s) * axis_step.x;
                const float2 step_y = float2(-s, c) * axis_step.y;
                const float density_x = min(length(clipToScreenPixels(projectToClip(world_center + step_x, element.depth)) - screen_center), length(clipToScreenPixels(projectToClip(world_center - step_x, element.depth)) - screen_center)) / axis_step.x;
                const float density_y = min(length(clipToScreenPixels(projectToClip(world_center + step_y, element.depth)) - screen_center), length(clipToScreenPixels(projectToClip(world_center - step_y, element.depth)) - screen_center)) / axis_step.y;

                // Grow the quad by the stroke half-width plus a pixel of anti-aliasing, per axis at that axis's own pixel density; the density floor keeps the exactly-edge-on case finite.
                const float margin_pixels = max(0.5 * thickness, 0.5) + 1.0;
                const float2 margin = margin_pixels / max(float2(density_x, density_y), 1e-4);
                const float2 corner = center + unit_corner * (half_extent + margin);
                output.position = corner;

                // Transform the grown corner.
                const float2 p_rot = float2((c * corner.x - s * corner.y) + xf.x, (s * corner.x + c * corner.y) + xf.y);
                output.vertex = projectToClip(p_rot, element.depth);

                return output;
            }
            
            float cross2d(in float2 v1, in float2 v2)
            {
                return v1.x * v2.y - v1.y * v2.x;
            }

            // Unrolled loop, hardware reciprocal, combined operations
            float sdConvexPolygon(in float2 p, in float2 v[8], in int count)
            {
                // Initial squared distance
                float d = dot(p - v[0], p - v[0]);

                // Consider query point inside to start.
                float side = -1.0;
                
                [unroll]
                for (int i = 0; i < 8; ++i)
                {
                    if (i >= count) break;
                    
                    int j = (i == 0) ? count - 1 : i - 1;
                    
                    // Distance to a polygon edge.
                    const float2 e = v[i] - v[j];
                    const float2 w = p - v[j];
                    const float we = dot(w, e);
                    const float ee = dot(e, e);
                    
                    // Use hardware reciprocal instead of division
                    const float inv_ee = rcp(ee);
                    const float2 b = w - e * clamp(we * inv_ee, 0.0, 1.0);
                    const float bb = dot(b, b);

                    // Combined min operation
                    d = min(d, bb);

                    // If the query point is outside any edge then it is outside the entire polygon.
                    // This depends on the CCW winding order of points.
                    // Conditional assignment without branching
                    const float s = cross2d(w, e);
                    side = (s >= 0.0) ? 1.0 : side;
                }

                return side * sqrt(d);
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
                
                // Use rcp instead of division
                const float inv_alpha = rcp(alpha_out);
                c_out = c_out * inv_alpha;

                return float4(c_out, alpha_out);
            }
            
            half4 frag(fragInput input) : SV_Target
            {
                // Every pixel of an instance reads the same buffer element, so the load is served from cache.
                const polygonGeometryElement element = element_buffer[input.instance_index];

                const int pointCount = element.pointCount;
                const bool drawOutline = isOutlineFill(element.fillOptions);
                const bool drawInterior = isInteriorFill(element.fillOptions);

                // Direct load without intermediate array
                float2 points[8];
                points[0] = element.points01.xy;
                points[1] = element.points01.zw;
                points[2] = element.points23.xy;
                points[3] = element.points23.zw;
                points[4] = element.points45.xy;
                points[5] = element.points45.zw;
                points[6] = element.points67.xy;
                points[7] = element.points67.zw;

                const float dw = sdConvexPolygon(input.position, points, pointCount);

                const float radius = element.radius;

                // Screen-space derivative of the distance field: one screen pixel expressed in distance-field units at this pixel. Deriving the stroke width and its anti-aliased edge from this keeps both a constant screen size even under a foreshortened, shallow viewing angle, where a single screen pixel covers an anisotropic footprint in local space.
                const float fw = max(fwidth(dw), 1e-5);

                // Stroke half-width in screen pixels, floored at half a pixel so a hairline stays a solid pixel wide.
                const float halfwidth = max(0.5 * thickness, 0.5) * fw;

                // Reject pixels beyond the stroke's outer anti-aliased edge.
                clip(radius + halfwidth + fw - dw);

                const half4 color = half4(element.color);

                // If filled, fill the interior with one pixel of anti-aliasing at the edge; the fill is the instance color, faded by fillAlpha when an outline distinguishes it.
                half4 interior = half4(0, 0, 0, 0);
                if (drawInterior)
                {
                    const half fill_alpha = drawOutline ? half(color.a * fillAlpha) : color.a;
                    interior = half4(color.rgb, fill_alpha * saturate((radius - dw) / fw + 0.5));
                }

                // Solid stroke core with one pixel of anti-aliasing at the stroke edge (a coverage approximation).
                half4 outline = half4(0, 0, 0, 0);
                if (drawOutline)
                    outline = half4(color.rgb, color.a * saturate((halfwidth - abs(dw - radius)) / fw + 0.5));

                return blend_colors(outline, interior);
            }
            
            ENDHLSL
        }
    }
}
