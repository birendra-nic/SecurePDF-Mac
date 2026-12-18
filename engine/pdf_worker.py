"""Pinned offline ActualText index and source-stream-preserving PDF adapter.

Fixed files in a private caller workspace, NDJSON protocol v1. No URL input,
network, arbitrary executable, parser image rendering or dynamic code download.
"""
import io,json,logging,math,os,resource,stat,sys,uuid
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent/'vendor'))
import pypdf
sys.path.insert(0,str(Path(__file__).resolve().parent))
import existing_text
from pypdf import PdfReader,PdfWriter
from pypdf.generic import ContentStream,TextStringObject,ByteStringObject,ArrayObject,NameObject,Fit,NullObject
from pypdf import filters
for key in ['MAX_DECLARED_STREAM_LENGTH','MAX_ARRAY_BASED_STREAM_OUTPUT_LENGTH','JBIG2_MAX_OUTPUT_LENGTH','LZW_MAX_OUTPUT_LENGTH','RUN_LENGTH_MAX_OUTPUT_LENGTH','ZLIB_MAX_OUTPUT_LENGTH']:
    setattr(filters,key,16*1024*1024)
logging.disable(logging.CRITICAL)
MAX_FILE=100*1024*1024
MAX_PAGE_OPERATORS=300_000
class Rejected(Exception):pass
def no_external_decoder(*args,**kwargs):raise Rejected('PDF_FILTER_UNSUPPORTED')
filters.JBIG2Decode.decode=no_external_decoder

def fixed(root,name):
    path=root/name
    s=path.lstat()
    if path.is_symlink() or not stat.S_ISREG(s.st_mode) or s.st_size>MAX_FILE:raise Rejected('PDF_INPUT_LIMIT')
    return path

def read(root,name):
    path=fixed(root,name)
    # A private root excludes other ordinary accounts; NOFOLLOW rejects aliases.
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    with os.fdopen(fd,'rb') as f:pdf=PdfReader(io.BytesIO(f.read()),strict=True)
    if pdf.is_encrypted or not 0<len(pdf.pages)<=1000 or sum(map(len,pdf.xref.values()))>100000:raise Rejected('PDF_INPUT_LIMIT')
    return pdf

def content_ops(page,reader,budget):
    data=page.get_contents()
    if data is None:return []
    size=len(data.get_data());budget[0]+=size
    if size>16*1024*1024 or budget[0]>128*1024*1024:raise Rejected('PDF_STREAM_LIMIT')
    ops=ContentStream(data,reader).operations
    if len(ops)>MAX_PAGE_OPERATORS:raise Rejected('PDF_OPERATOR_LIMIT')
    return ops

def logical_page(page,reader,budget):
    # Analysis-only proxy: rendering/resources/source bytes never change. Raw
    # glyph strings must remain bytes so ordinary ToUnicode decoding still runs.
    from copy import copy
    proxy=copy(page);ops=[];stack=[];actual_count=0;replacement_characters=0;owned_edit=False
    for operands,op in content_ops(page,reader,budget):
        if op in [b'Tj',b'TJ',b"'",b'"']:
            def raw(x):
                if isinstance(x,TextStringObject):return ByteStringObject(x.original_bytes)
                if isinstance(x,list):return ArrayObject([raw(y) for y in x])
                return x
            operands=[raw(x) for x in operands]
        if op==b'BDC':
            if len(operands)!=2:raise Rejected('PDF_TEXT_UNSUPPORTED')
            props=operands[1]
            if isinstance(props,NameObject):
                resources=page.get('/Resources',{});resources=resources.get_object() if hasattr(resources,'get_object') else resources
                properties=resources.get('/Properties',{});properties=properties.get_object() if hasattr(properties,'get_object') else properties
                props=properties.get(props,{})
            props=props.get_object() if hasattr(props,'get_object') else props
            actual=props.get('/ActualText') if isinstance(props,dict) else None
            if isinstance(props,dict) and props.get('/SecurePDFPositionedText')==1 and actual:
                owned_edit=True
            if actual is not None:
                if not isinstance(actual,str) or len(actual)>16384:raise Rejected('PDF_TEXT_LIMIT')
                actual_count+=1
            stack.append([str(actual),False] if actual is not None else None)
            if len(stack)>32:raise Rejected('PDF_TEXT_LIMIT')
        elif op==b'BMC':stack.append(None)
        elif op==b'EMC':
            if not stack:raise Rejected('PDF_TEXT_UNSUPPORTED')
            stack.pop()
        elif op in [b'Tj',b'TJ',b"'",b'"']:
            active=next((x for x in stack if x is not None),None)
            if active is not None:
                # Quote operators change line/spacing state. Keep those state
                # operations in the analysis stream before the replacement.
                if op==b"'":ops.append(([],b'T*'))
                if op==b'"':ops.extend([([operands[0]],b'Tw'),([operands[1]],b'Tc'),([],b'T*')])
                if active[1]:continue
                replacement_characters+=len(active[0])
                if replacement_characters>250000:raise Rejected('PDF_TEXT_LIMIT')
                active[1]=True;operands=[TextStringObject(active[0])];op=b'Tj'
        ops.append((operands,op))
    if stack:raise Rejected('PDF_TEXT_UNSUPPORTED')
    stream=ContentStream(None,reader);stream.operations=ops
    proxy[NameObject('/Contents')]=stream
    pieces=[];count=0
    def visit(text,cm,tm,font,size):
        nonlocal count
        if not text:return
        matrix=[tm[0]*cm[0]+tm[1]*cm[2],tm[0]*cm[1]+tm[1]*cm[3],tm[2]*cm[0]+tm[3]*cm[2],tm[2]*cm[1]+tm[3]*cm[3],tm[4]*cm[0]+tm[5]*cm[2]+cm[4],tm[4]*cm[1]+tm[5]*cm[3]+cm[5]]
        if not all(math.isfinite(x) and abs(x)<=1000000 for x in matrix+[size]):raise Rejected('PDF_TEXT_LIMIT')
        count+=len(text)
        if count>250000 or len(pieces)>=50000:raise Rejected('PDF_TEXT_LIMIT')
        pieces.append({'text':text,'matrix':matrix,'size':size})
    text=proxy.extract_text(visitor_text=visit)
    if text!=''.join(x['text'] for x in pieces):raise Rejected('PDF_TEXT_UNSUPPORTED')
    if owned_edit:
        from positioned_text import scan,indexed_words
        blocks,_,_,_=scan(reader,reader.get_page_number(page),content_ops)
        for block in blocks:
            if not block.get('owned') or not block['safe']:continue
            for piece in pieces:
                if (piece['text'].strip()==block['text'].strip()
                        and abs(piece['matrix'][4]-block['x'])<2
                        and abs(piece['matrix'][5]-block['baseline'])<2):
                    piece['text']=block['text']
                    piece['words']=indexed_words(block)
        text=''.join(piece['text'] for piece in pieces)
    return {'text':text,'runs':pieces,'actualTextSpans':actual_count}

def index(root):
    pdf=read(root,'input.pdf');pages=[];budget=[0];total=0
    for i,page in enumerate(pdf.pages):
        result=logical_page(page,pdf,budget);total+=len(result['text'])
        if total>2000000:raise Rejected('PDF_TEXT_LIMIT')
        pages.append(result);progress((i+1)/len(pdf.pages)*0.95)
    data=json.dumps({'version':1,'pages':pages},ensure_ascii=True).encode()
    if len(data)>16*1024*1024:raise Rejected('PDF_TEXT_LIMIT')
    output(root,'index.json',data)
    return {'pageCount':len(pages),'version':pypdf.__version__}

def output(root,name,data):
    fd=os.open(root/name,os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,'wb') as f:f.write(data)

def copy_remapped_outline(native, writer):
    """Copy only the staged outline, with destination references to writer pages."""
    def add(items, parent=None):
        previous = None
        for item in items:
            if isinstance(item, list):
                if previous is None:
                    raise Rejected('PDF_OUTLINE_INVALID')
                add(item, previous)
                continue
            destination = item.dest_array
            if isinstance(destination[0], NullObject):
                page = None
            else:
                page = native.get_destination_page_number(item)
                if not 0 <= page < len(writer.pages):
                    raise Rejected('PDF_OUTLINE_INVALID')
            previous = writer.add_outline_item(item.title, page, parent=parent,
                                               fit=Fit(destination[1], destination[2:]))
    add(native.outline)

def preserve(root, annotations_only=False, page_fidelity=False):
    plan_file=fixed(root,'plan.json')
    if plan_file.stat().st_size>262144:raise Rejected('INVALID_REQUEST')
    plan=json.loads(plan_file.read_bytes())
    primary=plan.pop('primarySource', None) if page_fidelity and isinstance(plan,dict) else None
    changed=plan.pop('changedDrawings', None) if page_fidelity and isinstance(plan,dict) else None
    if not isinstance(plan,dict) or set(plan)!={'version','sources','pages'} or type(plan['version']) is not int or plan['version']!=1 or type(plan['sources']) is not int or not 1<=plan['sources']<=20 or not isinstance(plan['pages'],list) or not 0<len(plan['pages'])<=1000:raise Rejected('INVALID_REQUEST')
    sources=[read(root,f'input-{i}.pdf') for i in range(plan['sources'])];native=read(root,'native.pdf')
    if len(native.pages)!=len(plan['pages']):raise Rejected('INVALID_REQUEST')
    if sum(fixed(root,f'input-{i}.pdf').stat().st_size for i in range(plan['sources']))>250*1024*1024:raise Rejected('PDF_INPUT_LIMIT')
    for p in plan['pages']:
        if not isinstance(p,dict) or set(p)!={'source','index'} or type(p['source']) is not int or type(p['index']) is not int or not 0<=p['source']<len(sources) or not 0<=p['index']<len(sources[p['source']].pages):raise Rejected('INVALID_REQUEST')
    if page_fidelity:
        if type(primary) is not bool or not isinstance(changed,list) or len(changed)>len(plan['pages']) or any(
                type(i) is not int or not 0<=i<len(plan['pages']) for i in changed):
            raise Rejected('INVALID_REQUEST')
        from page_fidelity import preserve_pages
        return preserve_pages(sources,native,plan['pages'],set(changed),primary,root,read,Rejected,progress)
    if annotations_only:
        from annotation_preservation import restore
        return restore(sources,native,plan['pages'],root,read,Rejected,progress)
    if any('/AcroForm' in p.trailer['/Root'] for p in sources):raise Rejected('PDF_STRUCTURE_UNSUPPORTED')
    same=len(sources)==1 and len(sources[0].pages)==len(plan['pages']) and all(p=={'source':0,'index':i} for i,p in enumerate(plan['pages']))
    writer=PdfWriter()
    if same:writer.clone_document_from_reader(sources[0])
    else:
        # Structural admission is independently enforced in Swift before worker
        # invocation. Catalog/form structures are never silently reconstructed.
        for source in sources:
            if any(k in source.trailer['/Root'] for k in ['/AcroForm','/StructTreeRoot','/Perms']):raise Rejected('PDF_STRUCTURE_UNSUPPORTED')
        for p in plan['pages']:writer.add_page(sources[p['source']].pages[p['index']])
        if sources[0].metadata:writer.add_metadata(sources[0].metadata)
        if '/Outlines' in native.trailer['/Root']:copy_remapped_outline(native,writer)
    for i,p in enumerate(plan['pages']):
        target=writer.pages[i];view=native.pages[i]
        # Content and all resource objects come exclusively from the immutable
        # source parser. Only command-backed geometry/annotations use native AP.
        for k in ['/Rotate','/MediaBox','/CropBox','/Annots']:
            if k in view:target[NameObject(k)]=view[k].clone(writer)
            elif k=='/Annots':target.pop(k,None)
        progress((i+1)/len(plan['pages'])*0.8)
    from annotation_preservation import retain_pdf_version
    retain_pdf_version(writer, [native, *sources], Rejected)
    writer.add_metadata({'/Producer':'SecurePDF offline · source-preserving LibreOffice compatibility'})
    path=root/'output.pdf';fd=os.open(path,os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,'wb') as f:writer.write(f)
    check=read(root,'output.pdf')
    for i,p in enumerate(plan['pages']):
        a=sources[p['source']].pages[p['index']].get_contents();b=check.pages[i].get_contents()
        if (a.get_data() if a else b'')!=(b.get_data() if b else b''):raise Rejected('PDF_CONTENT_CHANGED')
    return {'pageCount':len(check.pages),'version':pypdf.__version__}

def emit(status,result=None,error=None,value=None):
    print(json.dumps({'protocolVersion':1,'requestId':rid,'status':status,'result':result,'warnings':[],'error':error,'progress':value}),flush=True)
def progress(value):emit('progress',value=value)

def main():
    global rid
    rid=str(uuid.UUID(int=0))
    if os.getpgrp()!=os.getpid():os.setsid()
    sys.setrecursionlimit(256)
    resource.setrlimit(resource.RLIMIT_CPU,(110,110));resource.setrlimit(resource.RLIMIT_FSIZE,(MAX_FILE,MAX_FILE));resource.setrlimit(resource.RLIMIT_CORE,(0,0))
    try:
        frame=sys.stdin.buffer.readline(16385)
        if len(frame)>16384 or not frame.endswith(b'\n'):raise Rejected('FRAME_LIMIT')
        req=json.loads(frame)
        if not isinstance(req,dict) or set(req)!={'protocolVersion','requestId','command','input','options'} or type(req['protocolVersion']) is not int or req['protocolVersion']!=1 or req['input']!={} or req['options']!={}:raise Rejected('INVALID_REQUEST')
        uuid.UUID(req['requestId']);rid=req['requestId']
        root=Path(sys.argv[1]);s=root.lstat()
        if root.resolve()!=root or not stat.S_ISDIR(s.st_mode) or s.st_uid!=os.getuid() or s.st_mode&0o077:raise Rejected('PATH_REJECTED')
        if req['command']=='pdf_text_capabilities':
            # Import the same provider used by target checks; no document input,
            # network probe, executable download or optimistic target claim.
            import positioned_text
            result={'textEditingCapabilities':{'provider':'pypdf','version':pypdf.__version__,
                'features':['direct-text','positioned-text','target-ownership','glyph-fit-validation','stored-quarter-turns'],
                'pageRotations':[0,90,180,270],'targetVerificationRequired':True}}
        elif req['command']=='pdf_text_index':result=index(root)
        elif req['command']=='pdf_preserve_export':result=preserve(root)
        elif req['command']=='pdf_preserve_pages':result=preserve(root,page_fidelity=True)
        elif req['command']=='pdf_preserve_annotations':result=preserve(root,annotations_only=True)
        elif req['command']=='pdf_edit_existing_text':
            plan=fixed(root,'plan.json')
            if plan.stat().st_size>65536:raise Rejected('INVALID_REQUEST')
            result={'textEditTarget':existing_text.execute(root,read(root,'input.pdf'),json.loads(plan.read_bytes()),content_ops,read)}
        else:raise Rejected('COMMAND_UNSUPPORTED')
        emit('success',result=result)
    except (Rejected, existing_text.TextEditRejected) as e:emit('error',error={'code':str(e),'message':'Offline PDF compatibility could not complete safely.'})
    except Exception:emit('error',error={'code':'PDF_COMPATIBILITY_FAILED','message':'PDF compatibility failed; no source changed and no document content was logged.'})
if __name__=='__main__':main()
