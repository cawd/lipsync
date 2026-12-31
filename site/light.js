// Procedural light: silk folds sweeping up behind the demo.

(function () {
  const FRAG = `precision highp float;
uniform vec2 uRes;
uniform float uTime, uLive, uPulse, uDone, uIntro, uScale, uTop, uWide, uClimb, uGrain;
uniform vec2 uCenter, uTouch;

const vec3 DEEP  = vec3(0.05,0.05,0.20);
const vec3 IRIS  = vec3(0.45,0.34,1.0);
const vec3 BLUE  = vec3(0.25,0.52,1.0);
const vec3 ICE   = vec3(0.70,0.83,1.0);
const vec3 PEARL = vec3(0.99,0.97,0.99);
const vec3 CORAL = vec3(1.0,0.38,0.24);
const vec3 BLUSH = vec3(1.0,0.72,0.82);
const vec3 GROUND= vec3(0.027,0.027,0.075);

float hash(vec2 p){ p = fract(p*vec2(123.34,456.21)); p += dot(p,p+45.32); return fract(p.x*p.y); }
float noise(vec2 p){ vec2 i=floor(p), f=fract(p); f=f*f*(3.-2.*f);
  return mix(mix(hash(i),hash(i+vec2(1,0)),f.x), mix(hash(i+vec2(0,1)),hash(i+vec2(1,1)),f.x), f.y); }
float sq(float x){return x*x;}
float glow(vec2 p, vec2 c, vec2 r){ vec2 d=(p-c)/r; return exp(-dot(d,d)); }
mat2 rot(float a){float s=sin(a),c=cos(a);return mat2(c,-s,s,c);}

// One flowing fold of light. Folds all travel the same diagonal way.
void silk(inout vec3 col, vec2 p, float x0, float w, float seed, vec3 a, vec3 b, vec3 hi, float alpha, float soft){
  float t = uTime;
  float y = p.y;
  float c = x0 + (0.30+0.10*uLive)*sin(y*(0.9+0.5*fract(seed*0.37))+t*0.4+seed) + 0.08*sin(y*2.7-t*0.6+seed*2.3);
  float tw = 0.5+0.5*sin(y*1.1-t*0.35+seed*1.7);
  float hw = w*(0.45+0.75*tw);
  float d = (p.x-c)/hw;           // -1 trailing edge, +1 leading edge
  if (d > 1.6 || d < -1.6) return;
  float v = clamp(d*0.5+0.5,0.,1.);
  float cov = smoothstep(1.+soft*0.4,1.-soft*0.4,d)*smoothstep(-1.-soft,-0.2,d);
  float along = exp(-sq((y-0.5*sin(seed*2.1))/(2.2+0.3*uLive)));
  vec3 cc = mix(a,b,smoothstep(0.1,0.7,v));
  cc = mix(cc,hi,smoothstep(0.62,1.,v)*(0.55+0.45*tw));
  cc += 0.025*sin(v*14.+y*2.+seed*3.+sin(y*3.+v*4.));
  float k = along*alpha;
  col = mix(col,cc,cov*k);
  float rw = 0.025+soft*0.25;
  float e = (d-1.)*hw/0.3;
  vec3 rim = exp(-abs(vec3(e-rw,e,e+rw))/rw);
  col += rim*vec3(0.6,0.38,0.5)*k*(0.3+0.7*tw)*0.8;
}

void main(){
  vec2 frag = gl_FragCoord.xy;
  vec2 p = (frag-uCenter)/uScale;
  float t = uTime;
  vec2 tp = (uTouch-uCenter)/uScale;
  vec2 dm = p-tp;
  float near = exp(-dot(dm,dm)*2.5);
  float W = uWide;

  vec3 col = GROUND;
  col = mix(col, DEEP*1.4, glow(p,vec2(0.,0.2),vec2(1.6*W,1.5)));
  col = mix(col, IRIS*0.8, glow(p,vec2(0.1*sin(t*0.3),0.),vec2(1.0*W,0.8))*0.9);
  col = mix(col, BLUE*0.85, glow(p,vec2(-0.7*W,0.3),vec2(0.55*W,0.9))*0.75);
  col = mix(col, CORAL*0.9, glow(p,vec2(0.75*W,0.0),vec2(0.4*W,0.6))*0.5);

  vec2 q = rot(-0.42)*vec2(p.x/mix(1.,W,0.75), p.y*0.8);
  q += 0.07*(vec2(noise(p*1.5+t*0.18),noise(p*1.5+9.-t*0.15))-0.5);
  q.x += 0.10*near*(dm.x+0.3) + 0.05*uPulse*sin(q.y*3.+t*4.);

  float g = 1.-0.10*uLive;
  vec2 q2 = rot(0.28)*q, q3 = rot(-0.25)*q;
  silk(col,q2,-1.85*g,0.60,1.0,DEEP,IRIS*0.75,BLUE,0.85,0.6);
  silk(col,q3, 1.80*g,0.60,7.0,DEEP,IRIS*0.8,mix(IRIS,BLUSH,0.6),0.85,0.6);
  silk(col,q,-1.40*g,0.48,2.3,IRIS*0.45,BLUE,ICE,0.92,0.16);
  silk(col,q2, 1.35*g,0.50,5.1,IRIS*0.5,mix(IRIS,BLUE,0.5),ICE,0.92,0.2);
  silk(col,q3,-1.05*g,0.20,9.3,BLUE*0.6,mix(BLUE,ICE,0.5),PEARL,0.9,0.05);
  silk(col,q, 1.05*g,0.36,8.4,mix(IRIS,CORAL,0.35)*0.8,CORAL,mix(BLUSH,PEARL,0.3),0.92,0.08);
  silk(col,q2,-0.70*g,0.40,3.3,IRIS*0.55,mix(IRIS,BLUE,0.6),ICE,0.9,0.12);
  silk(col,q3, 0.72*g,0.18,4.4,IRIS*0.6,mix(IRIS,BLUSH,0.55),PEARL,0.88,0.06);
  silk(col,q,-0.30*g,0.36,6.2,BLUE*0.65,mix(BLUE,ICE,0.55),PEARL,0.92,0.06);
  silk(col,q2, 0.30*g,0.30,11.2,mix(IRIS,CORAL,0.3)*0.8,mix(CORAL,BLUSH,0.35),PEARL,0.9,0.08);
  silk(col,q3, 0.00,0.16,12.7,IRIS*0.8,ICE,PEARL,0.9,0.04);

  col = mix(col, col*vec3(0.75,1.05,1.0)+vec3(0.,0.08,0.06), uDone*0.5*glow(p,vec2(0.),vec2(1.4,0.9)));
  col += IRIS*near*0.10;
  col += ICE*uPulse*0.06*glow(p,vec2(0.),vec2(0.9,0.7));

  // A calm clearing behind the copy; light climbs the sides around it.
  float wob = 0.12*(noise(vec2(p.x*1.3+t*0.1,p.y+1.))-0.5);
  float ax = abs(p.x)/W;
  float climb = smoothstep(0.35,1.4,ax)*uClimb;
  float top = smoothstep(uTop+0.25,uTop-0.55,p.y+wob-climb);
  float side = smoothstep(2.1,1.0,ax);
  float navFade = smoothstep(0.,0.16,1.-frag.y/uRes.y);
  col = mix(col, col*0.45, glow(p,vec2(0.,uTop),vec2(1.0,0.16))*0.8);
  col = mix(GROUND,col,top*side*uIntro*mix(0.35,1.,navFade));
  col = col/(1.+max(col-0.92,0.)*0.8);
  col += (hash(frag+fract(t)*91.)-0.5)*uGrain;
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
    const F = ['uTime', 'uLive', 'uPulse', 'uDone', 'uIntro', 'uScale', 'uTop', 'uWide', 'uClimb', 'uGrain'];
    for (const n of ['uRes', 'uCenter', 'uTouch', ...F]) U[n] = gl.getUniformLocation(pr, n);
    let k = 1, budget = 700000, grain = 0.02;
    const dbg = gl.getExtension('WEBGL_debug_renderer_info');
    if (dbg && /swiftshader|llvmpipe|software/i.test(gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL))) { budget = 90000; grain = 0.008; }
    return {
      degrade() { if (budget <= 50000) return false; budget = Math.max(50000, budget * 0.6); return true; },
      resize(w, h) {
        k = Math.min(1.5, Math.max(1, devicePixelRatio), Math.sqrt(budget / (w * h)));
        canvas.width = Math.max(1, Math.round(w * k)); canvas.height = Math.max(1, Math.round(h * k));
        gl.viewport(0, 0, canvas.width, canvas.height);
        gl.uniform1f(U.uGrain, grain);
        gl.uniform2f(U.uRes, canvas.width, canvas.height);
      },
      draw(s) {
        const H = canvas.height;
        for (const n of F) if (n !== 'uGrain') gl.uniform1f(U[n], n === 'uScale' ? s[n] * k : s[n]);
        gl.uniform2f(U.uCenter, s.cx * k, H - s.cy * k);
        gl.uniform2f(U.uTouch, s.tx * k, H - s.ty * k);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
      },
    };
  };
})();
