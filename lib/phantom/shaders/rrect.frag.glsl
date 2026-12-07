precision mediump float;
varying vec2 vLocal;
varying vec4 vParams;
varying vec4 vColor;
varying vec4 vCorners;
float sdRoundedBox(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + vec2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, vec2(0.0))) - r;
}
void main() {
    float sw = vParams.w;
    float cov;
    if (sw < 0.0) {
        // A shadow keeps its blur as a negative stroke width and its radius in
        // vParams.z. vCorners holds the surface: offset, spread and radius.
        // The surface rect is cut out, as CSS box-shadow does.
        float ds = sdRoundedBox(vLocal, vParams.xy, vParams.z);
        float inner = sdRoundedBox(vLocal + vCorners.xy, vParams.xy - vec2(vCorners.z), vCorners.w);
        cov = (1.0 - smoothstep(sw, -sw, ds)) * clamp(0.5 + inner, 0.0, 1.0);
    } else {
        // vCorners is tl, tr, br, bl. Local y points down, so y < 0 is the top.
        float r;
        if (vLocal.x < 0.0) {
            if (vLocal.y < 0.0) {
                r = vCorners.x;
            } else {
                r = vCorners.w;
            }
        } else {
            if (vLocal.y < 0.0) {
                r = vCorners.y;
            } else {
                r = vCorners.z;
            }
        }
        float d = sdRoundedBox(vLocal, vParams.xy, r);
        if (sw > 0.0) {
            // inside stroke: a ring occupying the SDF band d in [-sw, 0], so the
            // border sits INSIDE the box bounds (matches DOM box-sizing:border-box).
            cov = clamp(0.5 - (abs(d + sw * 0.5) - sw * 0.5), 0.0, 1.0);
        } else {
            cov = clamp(0.5 - d, 0.0, 1.0);
        }
    }
    gl_FragColor = vec4(vColor.rgb, vColor.a * cov);
}
