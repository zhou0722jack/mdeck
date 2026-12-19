#!/usr/bin/env python3
"""Run the actual patched Map wrappers and control bridge on a clean, disposable tree."""
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]


def find_submodule(name: str) -> Path:
    direct = root / name
    if (direct / '.git').exists() or (direct / 'src').exists():
        return direct
    common = Path(subprocess.check_output(
        ['git', '-C', str(root), 'rev-parse', '--git-common-dir'], text=True).strip())
    if not common.is_absolute():
        common = (root / common).resolve()
    cand = common.parent / name
    assert (cand / '.git').exists() or (cand / 'src').exists(), f'Missing {name} submodule'
    return cand


dxmt_repo = find_submodule('dxmt')

with tempfile.TemporaryDirectory(prefix='cs2-graphics-') as name:
    base = Path(name)
    dx = base / 'dxmt'
    dx.mkdir()
    patches = base / 'build/dxmt-patches'
    shutil.copytree(root / 'build/dxmt-patches', patches)
    src = dx / 'src'
    archive = subprocess.check_output(['git', '-C', str(dxmt_repo), 'archive', 'HEAD'])
    subprocess.run(['tar', '-xf', '-', '-C', str(dx)], input=archive, check=True)
    subprocess.run(['git', '-C', str(dx), 'init', '-q'], check=True)

    def run(*args):
        return subprocess.check_output(['bash', str(patches / 'apply.sh'), *args], text=True)

    assert 'applied 0026-' in run()
    assert '0026-cs2-crash.patch already applied' in run()
    wmt = (src / 'winemetal/unix/winemetal_unix.c').read_text()
    bridge = (src / 'winemetal/winemetal.h').read_text()
    adapter = (src / 'dxgi/dxgi_adapter.cpp').read_text()
    assert 'madeira_cs2_note(43, pVideoMemoryInfo->Budget, pVideoMemoryInfo->CurrentUsage)' in adapter
    assert wmt.count('&& cs2_enabled()) cs2_graphics(0, 0, 0);') == 2
    assert wmt.count('&& cs2_enabled()) cs2_graphics(1, 0, 0);') == 3
    assert 'cs2_ticket = cs2_enabled() ? cs2_gpu_commit() : 0;' in wmt
    assert wmt.count('cs2_retired(cs2_ticket, buffer)') == 2
    cpp = r'''
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#define DXMT_IOS 1
#define _WIN64 1
using UINT=unsigned;
using HRESULT=int;
using D3D11_MAP=int;
using ID3D11Resource=int;
struct D3D11_MAPPED_SUBRESOURCE { void *pData; };
#define FAILED(x) ((x)<0)
enum { DXGI_ERROR_WAS_STILL_DRAWING=-9, D3D11_MAP_READ=1, D3D11_MAP_WRITE_NO_OVERWRITE=5 };
static unsigned counts[5], calls, checks;
static bool on;
static unsigned cs2_thread_token(){checks++;return on;}
static void cs2_graphics(unsigned kind,uint64_t budget,uint64_t usage) {
    if(kind==4)assert(budget==900 && usage==700);
    assert(on); counts[kind]++;
}
''' + bridge[bridge.index('struct madeira_ctl_args {'):bridge.index('WINEMETAL_API void MadeiraCtl(')] + r'''
static void MadeiraCtl(madeira_ctl_args *a){
    switch(a->op){
''' + wmt[wmt.index('  case 40: a->ret = cs2_thread_token()'):wmt.index('  case 0: {', wmt.index('  case 40: a->ret = cs2_thread_token()'))] + r'''
    default: assert(false);
    }
}
''' + bridge[bridge.index('#if defined(__cplusplus) && defined(DXMT_IOS)'):bridge.index('WINEMETAL_API void MTLCommandQueue_addResidencySet')]
    for kind in ('imm', 'def'):
        text = (src / f'd3d11/d3d11_context_{kind}.cpp').read_text()
        wrapper = text[text.index('  Map(ID3D11Resource'):text.index('  HRESULT MapImpl(')]
        cpp += 'struct ' + kind + ' { HRESULT ' + wrapper.replace(' override {', ' {') + r'''
        HRESULT MapImpl(int *v,unsigned,int,unsigned,D3D11_MAPPED_SUBRESOURCE *out){
            calls++;
            if(*v>=0)out->pData=*v ? v : nullptr;
            return *v<0 ? *v : 0;
        }
};
'''
    cpp += r'''
template<typename C> void test(){
    C c;
    for(int v=-9;v<=1;v++) {
        D3D11_MAPPED_SUBRESOURCE out{&v};
        int result=c.Map(&v,0,1,0,&out);
        assert(result==(v<0?v:0));
        assert(out.pData==(v==0?nullptr:&v));
    }
}
int main(int argc,char**){
    on=argc>1;
    test<imm>();test<def>();
    madeira_cs2_note(43,900,700);
    assert(checks==1 && calls==22 && counts[2]==2*on && counts[3]==16*on && counts[4]==on);
}
'''
    exe = base / 'check'
    obj = base / 'check.o'
    cxx = shutil.which('clang++') or shutil.which('c++') or shutil.which('g++')
    cc = shutil.which('clang') or shutil.which('cc') or shutil.which('gcc')
    # Compile without exceptions/RTTI and link with C driver so minimal Linux hosts without libstdc++-dev run too.
    subprocess.run([cxx, '-std=c++20', '-fno-exceptions', '-fno-rtti', '-fno-threadsafe-statics',
                    '-fsanitize=address,undefined', '-x', 'c++', '-c', '-', '-o', str(obj)],
                   input=cpp, text=True, check=True)
    subprocess.run([cc, '-fsanitize=address,undefined', str(obj), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
    subprocess.run([str(exe), 'on'], check=True)
    assert 'reverted 0026-' in run('--revert')
    shutil.rmtree(dx / '.git')
    original = base / 'original'
    original.mkdir()
    subprocess.run(['tar', '-xf', '-', '-C', str(original)], input=archive, check=True)
    subprocess.run(['diff', '-qr', str(original), str(dx)], check=True)
    print('PASS complete 22-patch DXMT stack twice and clean reversal, Map result and output, expected busy, nil, failures, DXGI payload and off/on')
