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
// - Early rejection of pixels beyond the rim's outer edge
// - clip() instead of discard
// - Constant buffer for globals
// - Simplified fragment shader logic
// - Reduced redundant calculations
// - Proper pixel size calculation for orthographic and perspective cameras
// - Rim anti-aliasing derived per-pixel from fwidth() of the signed distance, keeping it one pixel wide even at shallow, foreshortened viewing angles
// - Quad margin grown per plane axis at that axis's own screen-pixel density, so a foreshortened view never clips the rim at the quad edge

Shader "Hidden/Physics2D/SDF_Point"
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

            // Only the SDF position interpolates; per-instance values are flat (nointerpolation) so they cost no per-pixel interpolation.
            struct fragInput
            {
                float4 vertex                       : SV_POSITION;
                float2 position                     : TEXCOORD0;
                nointerpolation half4 color         : COLOR;
            };

            struct pointElement
            {
                float2 position;
                float radius;
                float depth;
                float4 color;
            };

            // Use cbuffer for better constant packing
            cbuffer ShaderConstants
            {
                int transform_plane;
            };

            StructuredBuffer<pointElement> element_buffer;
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

                const pointElement element = element_buffer[instance_id];

                // Unit quad corner, independent of the mesh's authored extents; the fragment position is written once the quad is grown below.
                const float2 unit_corner = sign(input.vertex.xy);

                // Color.
                output.color = half4(element.color);

                const float radius = element.radius;
                const float2 position = element.position;

                // The rim of the disc the fragment draws sits at this radius in the quad's normalized space.
                const float ring_radius = 0.9;

                // Project the point center: the perspective pixel size needs the view depth, and the per-axis pixel densities below need its screen position.
                const float4 center_clip = projectToClip(position, element.depth);

                float pixel_size;
                if (unity_OrthoParams.w == 1.0f) // Orthographic
                {
                    // For orthographic projection, pixel size is constant
                    // unity_OrthoParams.x is the camera's orthographic size (half-height)
                    pixel_size = unity_OrthoParams.x / (_ScreenParams.y * 0.5);
                }
                else // Perspective
                {
                    // For perspective, pixel size increases with distance from camera
                    // center_clip.w is the view-space depth (distance from camera)
                    // UNITY_MATRIX_P[1][1] is 1/tan(fov/2) for vertical FOV
                    pixel_size = abs(center_clip.w / (_ScreenParams.y * UNITY_MATRIX_P[1][1] * 0.5));
                }

                // Quad sized in pixels.
                const float scaling = radius * pixel_size;

                // Screen-pixel density along each plane axis, stepping one normalized quad unit: a shallow viewing angle foreshortens an axis, so covering the rim's screen pixels there takes a larger margin in normalized units.
                // Perspective makes the near side of a shape denser than the far side, so sample both signed directions and keep the smaller density.
                const float2 screen_center = clipToScreenPixels(center_clip);
                const float2 step_x = float2(scaling, 0.0);
                const float2 step_y = float2(0.0, scaling);
                const float density_x = min(length(clipToScreenPixels(projectToClip(position + step_x, element.depth)) - screen_center), length(clipToScreenPixels(projectToClip(position - step_x, element.depth)) - screen_center));
                const float density_y = min(length(clipToScreenPixels(projectToClip(position + step_y, element.depth)) - screen_center), length(clipToScreenPixels(projectToClip(position - step_y, element.depth)) - screen_center));

                // Grow the quad by two pixels beyond the rim, per axis at that axis's own pixel density, so its anti-aliasing never clips at the quad edge. The density floor keeps the exactly-edge-on case finite.
                const float margin_pixels = 2.0;
                const float2 margin = margin_pixels / max(float2(density_x, density_y), 1e-4);
                const float2 corner = unit_corner * (ring_radius + margin);
                output.position = corner;

                const float2 p = (corner * scaling) + position.xy;
                output.vertex = projectToClip(p, element.depth);
                
                return output;
            }

            half4 frag(fragInput input) : SV_Target
            {
                const float radius = 0.9;
                
                // Distance to point circumference.
                const float dw = length(input.position.xy);

                // Screen-space derivative of the distance field: one screen pixel expressed in distance-field units at this pixel. Deriving the rim's anti-aliasing from this keeps it one pixel wide even under a foreshortened, shallow viewing angle, where a single screen pixel covers an anisotropic footprint in local space.
                const float fw = max(fwidth(dw), 1e-5);

                // Reject pixels beyond the rim's anti-aliased edge.
                clip(radius + fw - dw);

                half4 color = input.color;

                // Solid disc with one pixel of anti-aliasing at the rim (a coverage approximation).
                color.a *= saturate((radius - dw) / fw + 0.5);

                return color;
            }
            
            ENDHLSL
        }
    }
}
