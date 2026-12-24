/* A numeric loop compiled to native code services a moving nursery collection.
 * When it runs inside a parameter default, a disposer, or an async body before
 * its first `await`, the scopes suspended underneath it must be rewritten.
 * `churn` fills the nursery, reaches such a checkpoint, and then reuses the
 * vacated cells so that a stale scope pointer cannot pass unnoticed. */
#include <JavaScriptCore/JavaScript.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

extern JSGlobalContextRef ZJSGlobalContextCreateGarbageCollected(bool enable_jit);

static const char setup[] =
    "var sink=[],log=[];"
    "function alloc(n){var k;for(var i=0;i<n;i++)k={i:i,a:[i],s:'x'+i};return k}"
    "function hot(n){var total=0;var i=0;while(i<n){total=total+i;i=i+1}return total}"
    "function refill(n){sink=[];for(let i=0;i<n;i++)sink.push(function named(){return i},async function(){return i})}"
    "function churn(){alloc(9000);hot(40000);refill(2000)}"
    "for(var w=0;w<20;w++)hot(4096);"
    "function run(name,body){log.push(name+':pending');var at=log.length-1;"
    "(async function(){var n=0;for(var i=0;i<20;i++)n+=await body(i);return n})()"
    ".then(function(n){log[at]=name+':'+n},function(e){log[at]=name+':'+e})}";

static const char* const cases[][3] = {
    { "async-body",
        "async function callee(){churn();return 1}"
        "run('t',async function(){const p=callee();return await p})", "t:20" },
    { "async-parameter-default",
        "async function callee(a=churn(),b={v:1}){await 0;return b.v}"
        "run('t',async function(){return await callee()})", "t:20" },
    { "async-receiver",
        "var o={v:1,async m(a=churn()){await 0;return this.v}};"
        "run('t',async function(){return await o.m()})", "t:20" },
    { "generator-parameter-default",
        "function* callee(a=churn()){yield 1}"
        "run('t',async function(){const p=Promise.resolve(1);const it=callee();return (await p)+it.next().value})", "t:40" },
    { "async-generator-parameter-default",
        "async function* callee(a=churn()){yield 1}"
        "run('t',async function(){const p=Promise.resolve(1);const it=callee();return (await p)+(await it.next()).value})", "t:40" },
    { "disposer",
        "run('t',async function(){let n=0;{const kept={v:1};using d={get [Symbol.dispose](){churn();return function(){churn();n+=kept.v}}}}"
        "return n+await Promise.resolve(1)})", "t:40" },
    { "suppressed-disposer-errors",
        "run('t',async function(){try{using a={[Symbol.dispose](){churn();throw 1}};using b={[Symbol.dispose](){churn();throw {v:2}}};throw 3}"
        "catch(e){return e.error===1&&e.suppressed.error.v===2&&e.suppressed.suppressed===3?1:0}})", "t:20" },
    { "await-constructor-getter",
        "run('t',async function(){const p=Promise.resolve(1);Object.defineProperty(p,'constructor',{get(){churn();return Promise}});return await p})", "t:20" },
    { "await-uses-intrinsic-promise",
        "var order=[];run('t',async function(i){if(i)return 0;const p=globalThis.Promise.resolve(1);const Promise=function(){};"
        "p.then(()=>order.push('a')).then(()=>order.push('b'));await p;order.push('w');await 0;await 0;return order.join()==='a,w,b'?1:0})", "t:1" },
};

static bool evaluate(JSGlobalContextRef ctx, const char* source, char* out, size_t size)
{
    JSStringRef script = JSStringCreateWithUTF8CString(source);
    JSValueRef exception = NULL;
    JSValueRef result = JSEvaluateScript(ctx, script, NULL, NULL, 1, &exception);
    JSStringRelease(script);
    JSValueRef shown = exception ? exception : result;
    JSStringRef text = shown ? JSValueToStringCopy(ctx, shown, NULL) : NULL;
    if (out) out[0] = 0;
    if (text) {
        if (out) JSStringGetUTF8CString(text, out, size);
        JSStringRelease(text);
    }
    return !exception && result;
}

int main(void)
{
    const size_t count = sizeof(cases) / sizeof(cases[0]);
    size_t passed = 0;
    for (size_t i = 0; i < count; i++) {
        char actual[256];
        JSGlobalContextRef ctx = ZJSGlobalContextCreateGarbageCollected(true);
        if (!ctx) return 1;
        bool ok = evaluate(ctx, setup, actual, sizeof(actual))
            && evaluate(ctx, cases[i][1], actual, sizeof(actual))
            && evaluate(ctx, "log.join()", actual, sizeof(actual))
            && strcmp(actual, cases[i][2]) == 0;
        if (ok) passed++;
        else fprintf(stderr, "%s: expected %s, got %s\n", cases[i][0], cases[i][2], actual);
        fflush(stderr);
        JSGlobalContextRelease(ctx);
    }
    printf("suspendable relocation: %zu/%zu checks passed\n", passed, count);
    return passed == count ? 0 : 1;
}
