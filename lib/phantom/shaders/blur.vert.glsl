attribute vec2 aPos;
attribute vec2 aUV;
attribute vec2 aLocal;
attribute vec4 aBox;
attribute vec2 aStep;
attribute vec4 aCorners;
varying vec2 vUV;
varying vec2 vLocal;
varying vec4 vBox;
varying vec2 vStep;
varying vec4 vCorners;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
    vUV = aUV;
    vLocal = aLocal;
    vBox = aBox;
    vStep = aStep;
    vCorners = aCorners;
}
