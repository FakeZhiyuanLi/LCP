import {mathjax} from 'mathjax-full/js/mathjax.js';
import {TeX} from 'mathjax-full/js/input/tex.js';
import {SVG} from 'mathjax-full/js/output/svg.js';
import {liteAdaptor} from 'mathjax-full/js/adaptors/liteAdaptor.js';
import {RegisterHTMLHandler} from 'mathjax-full/js/handlers/html.js';
import {AllPackages} from 'mathjax-full/js/input/tex/AllPackages.js';

const adaptor = liteAdaptor();
RegisterHTMLHandler(adaptor);
// Undefined macros and TeX errors must be reported, not drawn: leave out noundefined and noerrors.
const packages = AllPackages.filter((p) => !['bussproofs', 'noundefined', 'noerrors'].includes(p));
const tex = new TeX({packages, formatError: (jax, err) => { throw err; }});
const svg = new SVG({fontCache: 'none'});
const html = mathjax.document('', {InputJax: tex, OutputJax: svg});

// LCP: TeX source to a standalone SVG string, or an error message. Display or inline style.
globalThis.lcpTypeset = function (source, display, widthEm) {
  try {
    const node = html.convert(source, {display: !!display, em: 16, ex: 8, containerWidth: 16 * (widthEm || 40)});
    return JSON.stringify({svg: adaptor.innerHTML(node)});
  } catch (e) {
    return JSON.stringify({error: String((e && e.message) || e)});
  }
};
globalThis.lcpMathJaxVersion = mathjax.version;
