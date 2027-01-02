// Procedural wallpaper: a few silk folds on one diagonal.
// Config/dmg/render.mjs reuses everything above main().
// All geometry is in CSS pixels, measured from the top left of the canvas.

(function () {
  const FRAG = `precision highp float;
uniform vec2 uRes;     // canvas size
uniform float uK;      // device pixels per CSS pixel
uniform vec4 uWin;     // window: center x, top, half width, height
uniform vec4 uCopy;    // copy: half width, top, bottom, button center y
uniform float uTime, uLive, uIntro, uGrain;

const vec3 DEEP  = vec3(0.05,0.05,0.20);
const vec3 IRIS  = vec3(0.45,0.34,1.0);
const vec3 BLUE  = vec3(0.25,0.52,1.0);
const vec3 ICE   = vec3(0.70,0.83,1.0);
const vec3 PEARL = vec3(0.99,0.97,0.99);
const vec3 CORAL = vec3(1.0,0.36,0.20);
const vec3 EMBER = vec3(1.0,0.62,0.40);
const vec3 GROUND= vec3(0.027,0.027,0.075);

float hash(vec2 p){ p = fract(p*vec2(123.34,456.21)); p += dot(p,p+45.32); return fract(p.x*p.y); }
float sq(float x){ return x*x; }
float glow(vec2 p, vec2 c, vec2 r){ vec2 d=(p-c)/r; return exp(-dot(d,d)); }
float box(vec2 p, vec2 c, vec2 h){ vec2 d=abs(p-c)-h; return length(max(d,0.))+min(max(d.x,d.y),0.); }

const vec2 DIR = vec2(0.5270,-0.8499); // up and to the right

// One fold. Its lit edge passes through o. The body trails off to the left
// and the fold tapers to nothing over len.x below and len.y above o.
// tilt turns the fold off the shared diagonal; heat warms one stretch of its edge.
void silk(inout vec3 col, vec2 p, vec2 o, float tilt, float w, vec2 len, float seed, vec3 a, vec3 b, vec3 hi, float alpha, float soft, vec2 heat){
  vec2 dir = normalize(DIR+vec2(tilt,0.));
  vec2 r = p-o;
  float s = dot(r,dir);
  float n = dot(r,vec2(-dir.y,dir.x));
  float u = s>0. ? s/len.y : -s/len.x;
  if (u>1.) return;
  float env = 1.-smoothstep(0.25,1.,u);
  float t = uTime;
  // Peak speed of the edge is 16*0.5 + 4*0.5 = 10 px per unit of uTime.
  float c = 80.*(sin(s*0.0042+seed)-sin(seed)) + 16.*sin(s*0.006+t*0.5+seed*1.3) + 4.*sin(s*0.011-t*0.5+seed*2.3);
  float tw = 0.5+0.5*sin(s*0.005+t*0.35+seed*1.7);
  float hw = w*(0.55+0.45*tw)*mix(0.35,1.,env);
  float d = (n-c)/hw;              // 0 at the lit edge, -1 at the tail
  if (d>0.6 || d<-1.3) return;
  float aa = max(soft, 1.5/(hw*uK));
  float v = clamp(d+1.,0.,1.);
  float cov = smoothstep(aa*0.5,-aa*0.5,d)*smoothstep(0.,0.75,v);
  float hot = heat.y*exp(-sq((s-heat.x)/110.));
  float warm = hot*smoothstep(0.55,0.9,v);
  b = mix(b,vec3(0.95,0.3,0.55),min(1.,warm*1.6));
  b = mix(b,CORAL,smoothstep(0.35,0.8,warm));
  hi = mix(hi,EMBER,hot);
  vec3 cc = mix(a,b,smoothstep(0.15,0.75,v));
  cc = mix(cc,hi,smoothstep(0.72,1.,v)*(0.5+0.5*tw));
  cc += 0.018*sin(v*13.+s*0.008+seed*3.+sin(s*0.01+v*4.));
  float k = env*alpha;
  col = mix(col,cc,cov*k);
  float rw = max(2.2+soft*60., 1.2/uK);
  float e = (n-c)/rw;
  vec3 rim = exp(-abs(vec3(e-0.5,e,e+0.5)));
  col += rim*mix(hi,vec3(0.9,0.8,1.),0.4*(1.-hot))*k*(0.25+0.6*tw+0.3*hot)*(1.-smoothstep(0.05,0.4,soft))*0.7;
}

void main(){
  vec2 frag = gl_FragCoord.xy;
  vec2 p = vec2(frag.x/uK, uRes.y-frag.y/uK);
  // Work in a space about 800 units tall so the folds keep their shape.
  float z = max(uRes.y, uRes.x*0.55)/800.;
  vec2 q = p/z, R = uRes/z;
  vec2 cool = vec2(0.);

  vec3 col = vec3(0.045,0.045,0.16);
  col = mix(col, vec3(0.16,0.13,0.48), glow(q,R*vec2(0.62,0.3),R*vec2(0.7,0.7)));
  col = mix(col, BLUE*0.55, glow(q,R*vec2(0.08,0.75),R*vec2(0.4,0.55))*0.8);
  col = mix(col, IRIS*0.8, glow(q,R*vec2(0.9,0.15),R*vec2(0.4,0.45))*0.7);

  float L = 1400.;
  silk(col,q,R*vec2(0.30,0.45), 0.20, 420., vec2(L), 1.2, DEEP,IRIS*0.7,BLUE, 0.9,0.45,cool);
  silk(col,q,R*vec2(0.62,0.5), -0.10, 380., vec2(L), 4.4, DEEP,IRIS*0.8,BLUE*0.95, 0.9,0.35,cool);
  silk(col,q,R*vec2(0.17,0.55), -0.12, 300., vec2(900.,900.), 5.6, IRIS*0.4,BLUE,ICE, 0.95,0.05,cool);
  silk(col,q,R*vec2(1.02,0.5), 0.12, 460., vec2(L), 3.1, DEEP,IRIS*0.75,mix(BLUE,IRIS,0.4), 0.9,0.3,cool);
  silk(col,q,R*vec2(0.90,0.52), -0.08, 340., vec2(1000.,1000.), 2.2, IRIS*0.4,mix(IRIS,BLUE,0.55),ICE, 0.95,0.04,vec2(-170.,1.));
  silk(col,q,R*vec2(1.08,0.8), -0.2, 200., vec2(700.,700.), 4.0, IRIS*0.4,mix(IRIS,BLUE,0.3),mix(ICE,IRIS,0.35), 0.85,0.08,cool);

  col *= 0.92+0.08*uLive;
  col = col/(1.+max(col-0.92,0.)*0.8);
  col += (hash(frag)-0.5)*uGrain;
  gl_FragColor = vec4(col,1.);
}
`;

  window.createLight = function (canvas) {
    const gl = canvas.getContext('webgl', { antialias: false, alpha: false });
    if (!gl) return null;
    const sh = (type, src) => {
      const s = gl.createShader(type); gl.shaderSource(s, src); gl.compileShader(s);
      if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) console.error(gl.getShaderInfoLog(s));
      return s;
    };
    const pr = gl.createProgram();
    gl.attachShader(pr, sh(gl.VERTEX_SHADER, 'attribute vec2 a;void main(){gl_Position=vec4(a,0.,1.);}'));
    gl.attachShader(pr, sh(gl.FRAGMENT_SHADER, FRAG));
    gl.linkProgram(pr);
    if (!gl.getProgramParameter(pr, gl.LINK_STATUS)) return null;
    gl.useProgram(pr);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
    const a = gl.getAttribLocation(pr, 'a');
    gl.enableVertexAttribArray(a); gl.vertexAttribPointer(a, 2, gl.FLOAT, false, 0, 0);
    const U = {};
    const F = ['uTime', 'uLive', 'uIntro'];
    for (const n of ['uRes', 'uK', 'uWin', 'uCopy', 'uGrain', ...F]) U[n] = gl.getUniformLocation(pr, n);
    let budget = 1100000, grain = 0.02;
    const dbg = gl.getExtension('WEBGL_debug_renderer_info');
    if (dbg && /swiftshader|llvmpipe|software/i.test(gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL))) { budget = 500000; grain = 0.012; }
    return {
      degrade() { if (budget <= 90000) return false; budget = Math.max(90000, budget * 0.6); return true; },
      resize(w, h) {
        const k = Math.min(1.5, Math.max(1, devicePixelRatio), Math.sqrt(budget / (w * h)));
        canvas.width = Math.max(1, Math.round(w * k)); canvas.height = Math.max(1, Math.round(h * k));
        gl.viewport(0, 0, canvas.width, canvas.height);
        gl.uniform1f(U.uGrain, grain);
        gl.uniform1f(U.uK, canvas.height / h);
        gl.uniform2f(U.uRes, w, h);
      },
      draw(s) {
        for (const n of F) gl.uniform1f(U[n], s[n]);
        gl.uniform4fv(U.uWin, s.win);
        gl.uniform4fv(U.uCopy, s.copy);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
      },
    };
  };
})();
