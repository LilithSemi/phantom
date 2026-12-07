precision mediump float;
uniform sampler2D uTex;
varying vec2 vUV;
varying vec2 vLocal;
varying vec4 vBox;
varying vec2 vStep;
varying vec4 vCorners;
float sdRoundedBox(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + vec2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, vec2(0.0))) - r;
}
void main() {
    // One direction of a separable gaussian. vStep is the UV step of one tap,
    // vBox.z the sigma in taps and vBox.w the taps on each side.
    float sigma = vBox.z;
    vec3 sum = vec3(0.0);
    float total = 0.0;
    for (int i = -7; i <= 7; i++) {
        float t = float(i);
        if (abs(t) <= vBox.w) {
            float w = exp(-0.5 * t * t / (sigma * sigma));
            sum += texture2D(uTex, vUV + vStep * t).rgb * w;
            total += w;
        }
    }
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
    // The backdrop is taken as opaque, so the alpha is the box coverage.
    float cov = clamp(0.5 - sdRoundedBox(vLocal, vBox.xy, r), 0.0, 1.0);
    gl_FragColor = vec4(sum / total, cov);
}
