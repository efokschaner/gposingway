/*
 * DeathPixie.fx
 * ReShade shader by Claude / Anthropic
 *
 * Effects:
 *  1. All pixels are darkened / brightness-compressed
 *  2. Pixels close in hue to EmissiveColor get an emissive boost instead of being darkened
 *  3. Background (depth > DepthThreshold) is replaced with a rotatable 2-color gradient (applied last)
 */

#include "ReShade.fxh"

#define PI 3.14159265358979

// ---------------------------------------------------------------------------
// UI Parameters
// ---------------------------------------------------------------------------

uniform float DepthThreshold
<
    ui_type    = "slider";
    ui_label   = "Depth Threshold";
    ui_tooltip = "Pixels beyond this depth become the gradient background. "
                 "0 = camera, 1 = horizon/far plane.";
    ui_min     = 0.0;
    ui_max     = 1.0;
    ui_step    = 0.001;
> = 0.95;

uniform float3 BgColorTop
<
    ui_type    = "color";
    ui_label   = "Background Color (Start)";
    ui_tooltip = "Gradient color at the start of the axis "
                 "(top when angle=0, left when angle=90).";
> = float3(0.0, 0.0, 0.0);

uniform float3 BgColorBottom
<
    ui_type    = "color";
    ui_label   = "Background Color (End)";
    ui_tooltip = "Gradient color at the end of the axis "
                 "(bottom when angle=0, right when angle=90).";
> = float3(1.0, 0.0, 0.0);

uniform float BgGradientAngle
<
    ui_type    = "slider";
    ui_label   = "Gradient Angle";
    ui_tooltip = "Rotation of the gradient axis in degrees. "
                 "0 = top-to-bottom, 90 = left-to-right, "
                 "180 = bottom-to-top, 270 = right-to-left. "
                 "Tip: small offsets from 0 simulate a tilted horizon.";
    ui_min     = -180.0;
    ui_max     =  180.0;
    ui_step    = 0.5;
> = 0.0;

uniform float BgGradientMidpoint
<
    ui_type    = "slider";
    ui_label   = "Gradient Midpoint";
    ui_tooltip = "Position along the gradient axis where the mix is exactly 50/50. "
                 "0.0 = start, 1.0 = end. Works like the CSS gradient midpoint hint.";
    ui_min     = 0.01;
    ui_max     = 0.99;
    ui_step    = 0.01;
> = 0.5;

uniform float BackgroundBlend
<
    ui_type    = "slider";
    ui_label   = "Background Blend";
    ui_tooltip = "0 = hard replace with gradient. "
                 "1 = tint original scene with gradient colors.";
    ui_min     = 0.0;
    ui_max     = 1.0;
    ui_step    = 0.01;
> = 0.0;

uniform float DarknessAmount
<
    ui_type    = "slider";
    ui_label   = "Darkness Amount";
    ui_tooltip = "Overall darkness level. Uses a power curve so highlights "
                 "resist crushing more than midtones/shadows. "
                 "1.0 = very dark, 0.0 = no change.";
    ui_min     = 0.0;
    ui_max     = 1.0;
    ui_step    = 0.01;
> = 0.75;

uniform float HighlightRetention
<
    ui_type    = "slider";
    ui_label   = "Highlight Retention";
    ui_tooltip = "How much bright pixels resist the darkening curve. "
                 "0.0 = uniform crush (linear). 1.0 = highlights largely preserved, "
                 "only shadows/midtones get crushed.";
    ui_min     = 0.0;
    ui_max     = 1.0;
    ui_step    = 0.01;
> = 0.6;

uniform float3 EmissiveColor
<
    ui_type    = "color";
    ui_label   = "Emissive Color";
    ui_tooltip = "Pixels close to this hue receive the emissive boost. "
                 "Only the hue is used for matching — brightness and "
                 "saturation of the picked color are ignored.";
> = float3(1.0, 0.0, 0.0);

uniform float HueSensitivity
<
    ui_type    = "slider";
    ui_label   = "Hue Sensitivity";
    ui_tooltip = "How closely a pixel must match the emissive hue to be boosted. "
                 "Higher = stricter match. Lower = wider range of similar hues.";
    ui_min     = 0.0;
    ui_max     = 1.0;
    ui_step    = 0.01;
> = 0.5;

uniform float EmissiveStrength
<
    ui_type    = "slider";
    ui_label   = "Emissive Strength";
    ui_tooltip = "How bright the emissive boost gets. "
                 "Values > 1 blow out to HDR-like whites.";
    ui_min     = 0.0;
    ui_max     = 4.0;
    ui_step    = 0.05;
> = 2.0;

uniform float EmissiveSmoothness
<
    ui_type    = "slider";
    ui_label   = "Emissive Blend Smoothness";
    ui_tooltip = "Soft width of the transition into the emissive region. "
                 "Higher = softer glow edges.";
    ui_min     = 0.01;
    ui_max     = 0.5;
    ui_step    = 0.01;
> = 0.15;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

// Extracts hue angle [0, 6) from an RGB color.
// Returns -1 if the color is too dark or achromatic to have a meaningful hue.
float GetHue(float3 col)
{
    float maxChan = max(col.r, max(col.g, col.b));
    float minChan = min(col.r, min(col.g, col.b));
    float chroma  = maxChan - minChan;

    if (maxChan < 0.05 || chroma < 0.05)
        return -1.0;

    float hue = 0.0;
    if (maxChan == col.r)
        hue = (col.g - col.b) / chroma;
    else if (maxChan == col.g)
        hue = (col.b - col.r) / chroma + 2.0;
    else
        hue = (col.r - col.g) / chroma + 4.0;

    if (hue < 0.0) hue += 6.0;
    return hue;
}

// Returns 0..1 similarity of col's hue to targetCol's hue,
// weighted by col's saturation so desaturated pixels score low.
float ColorScore(float3 col, float3 targetCol)
{
    float hueA = GetHue(col);
    float hueB = GetHue(targetCol);

    if (hueA < 0.0 || hueB < 0.0)
        return 0.0;

    // Angular distance on the hue wheel [0, 3], normalised to [0, 1]
    float dist = abs(hueA - hueB);
    if (dist > 3.0) dist = 6.0 - dist;
    float hueSimilarity = 1.0 - (dist / 3.0);

    // Weight by saturation so grey pixels never get boosted
    float maxChan = max(col.r, max(col.g, col.b));
    float minChan = min(col.r, min(col.g, col.b));
    float sat = (maxChan < 0.05) ? 0.0 : (maxChan - minChan) / maxChan;

    return hueSimilarity * sat;
}

// ---------------------------------------------------------------------------
// Pixel Shader
// ---------------------------------------------------------------------------

float4 PS_DeathPixie(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float3 color = tex2D(ReShade::BackBuffer, uv).rgb;
    float  depth = ReShade::GetLinearizedDepth(uv);

    // ------------------------------------------------------------------
    // 1. Compute hue similarity to the chosen emissive color
    // ------------------------------------------------------------------
    float score = ColorScore(color, EmissiveColor);

    float emissiveMask = smoothstep(
        HueSensitivity - EmissiveSmoothness,
        HueSensitivity + EmissiveSmoothness,
        score
    );

    // ------------------------------------------------------------------
    // 2. Darken everything (non-linear power curve)
    //    Bright pixels resist the curve; shadows/midtones get crushed harder.
    // ------------------------------------------------------------------
    float gamma        = 1.0 + DarknessAmount * lerp(3.0, 8.0, HighlightRetention);
    float3 gammaCurve  = pow(saturate(color), gamma);
    float3 linearCrush = color * (1.0 - DarknessAmount);
    float3 darkened    = lerp(linearCrush, gammaCurve, HighlightRetention);

    // ------------------------------------------------------------------
    // 3. Emissive boost for hue-matched pixels
    // ------------------------------------------------------------------
    float3 emissive = color * EmissiveStrength;
    float3 result   = lerp(darkened, emissive, emissiveMask);

    // ------------------------------------------------------------------
    // 4. Background: rotatable gradient for pixels beyond depth threshold.
    //
    //    We rotate the UV coordinate around the screen centre by the chosen
    //    angle, then use the Y component of the rotated coordinate as the
    //    gradient axis. This produces a perfectly linear gradient at any
    //    angle with no stretching.
    //
    //    At angle=0 the axis is screen-vertical (top-to-bottom).
    //    At angle=90 it is screen-horizontal (left-to-right).
    //
    //    The midpoint hint then remaps the axis value so the 50/50 blend
    //    point lands exactly at BgGradientMidpoint, matching CSS behavior.
    // ------------------------------------------------------------------
    float isBg = step(DepthThreshold, depth);

    // Shift UV to centre, rotate, project onto Y axis
    float2 centered = uv - 0.5;
    float  rad      = BgGradientAngle * (PI / 180.0);
    float  sinA     = sin(rad);
    float  cosA     = cos(rad);

    float2 rotated = float2(
        centered.x * cosA - centered.y * sinA,
        centered.x * sinA + centered.y * cosA
    );

    // rotated.y runs [-0.5, 0.5]; remap to [0, 1]
    float axis = rotated.y + 0.5;

    // CSS-style midpoint remap: at axis == BgGradientMidpoint, t == 0.5
    float t;
    if (axis < BgGradientMidpoint)
        t = 0.5 * (axis / BgGradientMidpoint);
    else
        t = 0.5 + 0.5 * ((axis - BgGradientMidpoint) / (1.0 - BgGradientMidpoint));

    float3 gradientColor = lerp(BgColorTop, BgColorBottom, t);
    float3 bgColor       = lerp(gradientColor, lerp(color, gradientColor, 0.5), BackgroundBlend);

    float3 final = lerp(result, bgColor, isBg);

    final = saturate(final);

    return float4(final, 1.0);
}

// ---------------------------------------------------------------------------
// Technique
// ---------------------------------------------------------------------------

technique DeathPixie
<
    ui_label   = "Death Pixie";
    ui_tooltip = "Turns distant background into a rotatable gradient, crushes brightness, "
                 "and gives an emissive boost to pixels matching a chosen hue.";
>
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader  = PS_DeathPixie;
    }
}
