"""Office protocol v1: bounded OOXML admission and isolated installed LibreOffice.
No HTTP/UNO listener, shell, downloads, user profile reuse or document logging.
"""
import shutil
import json, os, plistlib, posixpath, re, resource, stat, subprocess, sys, tempfile, uuid, zipfile, signal
from pathlib import Path
from xml.etree import ElementTree as ET

COMMANDS=('office_capabilities','office_inspect','office_convert','office_docx_resave','office_xlsx_resave','office_pptx_create','office_rtf_create')
FORMATS={'docx':('word/document.xml','writer_pdf_Export','wordprocessingml.document.main+xml'),
         'xlsx':('xl/workbook.xml','calc_pdf_Export','spreadsheetml.sheet.main+xml'),
         'pptx':('ppt/presentation.xml','impress_pdf_Export','presentationml.presentation.main+xml')}
class Rejected(Exception):
    def __init__(self,code):self.code=code

def emit(rid,status,result=None,error=None,progress=None):
    print(json.dumps(dict(protocolVersion=1,requestId=rid,status=status,result=result,warnings=[],error=error,progress=progress)),flush=True)

def private_root(root):
    s=root.lstat()
    if not stat.S_ISDIR(s.st_mode) or s.st_uid!=os.getuid() or s.st_mode&0o077 or root.resolve()!=root:raise Rejected('PATH_REJECTED')

def admit(path):
    ext=path.suffix[1:]
    if ext not in FORMATS:raise Rejected('OFFICE_FORMAT_UNSUPPORTED')
    s=path.lstat()
    if not stat.S_ISREG(s.st_mode) or s.st_size>50*1024*1024:raise Rejected('OFFICE_INPUT_LIMIT')
    with path.open('rb') as source:
        if source.read(8)==bytes.fromhex('d0cf11e0a1b11ae1'):raise Rejected('OFFICE_ENCRYPTED_OR_LEGACY')
    fonts=set();parts=0;total=0;features=set();trees={}
    try:
        with zipfile.ZipFile(path) as z:
            entries=z.infolist()
            if len(entries)>4096:raise Rejected('OFFICE_ARCHIVE_LIMIT')
            names=set()
            for entry in entries:
                name=entry.filename
                if name in names or name.startswith('/') or '\\' in name or '..' in name.split('/') or '\x00' in name or stat.S_ISLNK(entry.external_attr>>16):raise Rejected('OFFICE_ARCHIVE_PATH')
                names.add(name);total+=entry.file_size
                if entry.flag_bits&1:raise Rejected('OFFICE_ENCRYPTED_OR_LEGACY')
                if entry.compress_type not in (zipfile.ZIP_STORED,zipfile.ZIP_DEFLATED) or entry.file_size>32*1024*1024 or total>200*1024*1024 or entry.file_size>max(1,entry.compress_size)*300:raise Rejected('OFFICE_ARCHIVE_LIMIT')
                if entry.is_dir():continue
                low=name.lower()
                if 'vbaproject' in low:features.add('macros')
                if 'embeddings/' in low or 'activex/' in low:features.add('embeddedObjects')
                if '_xmlsignatures/' in low:features.add('packageSignatures')
                if 'externallinks/' in low or low.endswith('connections.xml'):features.add('linkedData')
            required=FORMATS[ext][0]
            if required not in names or '[Content_Types].xml' not in names or '_rels/.rels' not in names:raise Rejected('OFFICE_INVALID_PACKAGE')
            for entry in entries:
                if not entry.filename.lower().endswith(('.xml','.rels')):continue
                if entry.file_size>8*1024*1024:raise Rejected('OFFICE_XML_LIMIT')
                data=z.read(entry);parts+=len(data)
                if parts>64*1024*1024:raise Rejected('OFFICE_XML_LIMIT')
                # Also rejects UTF-16 DTD spellings before native Office ever sees them.
                scan=data.replace(b'\x00',b'')
                if re.search(br'<!\s*(DOCTYPE|ENTITY)',scan,re.I):raise Rejected('OFFICE_XML_UNSAFE')
                tree=ET.fromstring(data);trees[entry.filename]=tree
                if entry.filename=='[Content_Types].xml':
                    content=' '.join(e.attrib.get('ContentType','') for e in tree)
                    main_types=[e.attrib.get('ContentType','').lower() for e in tree if e.attrib.get('PartName')=='/'+required]
                    macro_main={'docx':'ms-word.document.macroenabled.main+xml','xlsx':'ms-excel.sheet.macroenabled.main+xml','pptx':'ms-powerpoint.presentation.macroenabled.main+xml'}[ext]
                    if not any(FORMATS[ext][2].lower() in t or macro_main in t for t in main_types):raise Rejected('OFFICE_FORMAT_MISMATCH')
                    if 'macroenabled' in content.lower() or 'vbaproject' in content.lower():features.add('macros')
                for node in tree.iter():
                    if node.tag.rsplit('}',1)[-1]=='name' and node.attrib.get('val'):fonts.add(node.attrib['val'][:100])
                    tag=node.tag.rsplit('}',1)[-1]
                    if tag=='Relationship':
                        target=node.attrib.get('Target','')
                        if re.search(r'oleobject|activex',node.attrib.get('Type',''),re.I):features.add('embeddedObjects')
                        if node.attrib.get('TargetMode','').lower()=='external' or re.match(r'^[a-zA-Z][\w+.-]*:|^//',target):
                            if not node.attrib.get('Type','').lower().endswith('/hyperlink'):features.add('linkedData')
                            continue
                        if '\\' in target or '%' in target:raise Rejected('OFFICE_ARCHIVE_PATH')
                        # Internal ../ relationships are normal OOXML; normalize in-package only.
                        base=posixpath.dirname(posixpath.dirname(entry.filename)) if '/_rels/' in entry.filename else ''
                        resolved=posixpath.normpath(target.lstrip('/') if target.startswith('/') else posixpath.join(base,target)).split('#')[0]
                        if resolved.startswith('../') or (resolved not in names and target and not target.startswith('#')):raise Rejected('OFFICE_INVALID_RELATIONSHIP')
                    if tag in ('instrText','fldSimple','f'):
                        value=(node.text or '')+' '+node.attrib.get('{http://schemas.openxmlformats.org/wordprocessingml/2006/main}instr','')
                        if re.search(r'INCLUDETEXT|INCLUDEPICTURE|\bDDE\b|\bLINK\b|WEBSERVICE\s*\(|RTD\s*\(',value,re.I):features.add('linkedData')
                    for key,value in node.attrib.items():
                        if key.rsplit('}',1)[-1] in ('ascii','hAnsi','eastAsia','cs','typeface','name') and tag in ('rFonts','latin','ea','cs','name') and value and not value.startswith('+'):fonts.add(value[:100])
    except (zipfile.BadZipFile,ET.ParseError,RuntimeError,UnicodeError,ValueError):raise Rejected('OFFICE_INVALID_PACKAGE')
    return {'format':ext.upper(),'fontNames':used_fonts(trees,ext),'features':sorted(features),'archiveEntries':len(entries),'unpackedBytes':total}

def used_fonts(trees,ext):
    names=set()
    def collect(tree):
        for n in tree.iter():
            tag=n.tag.rsplit('}',1)[-1]
            for key,val in n.attrib.items():
                key=key.rsplit('}',1)[-1]
                if ((tag=='rFonts' and key in ('ascii','hAnsi','eastAsia','cs')) or (tag in ('latin','ea','cs') and key=='typeface') or (tag=='rFont' and key=='val')) and val.strip() and not val.startswith('+'):names.add(val[:100])
    if ext=='pptx':
        hindi=False
        for path,tree in trees.items():
            if path.startswith(('ppt/slides/','ppt/slideLayouts/','ppt/slideMasters/')) and not path.endswith('.rels'):
                collect(tree)
                hindi |= any(n.tag.rsplit('}',1)[-1]=='t' and any('\u0900'<=c<='\u097f' for c in n.text or '') for n in tree.iter())
        for path,tree in trees.items():
            if not path.startswith('ppt/theme/'):continue
            for n in tree.iter():
                tag=n.tag.rsplit('}',1)[-1]
                if tag in ('latin','ea','cs') and n.attrib.get('typeface'):names.add(n.attrib['typeface'][:100])
                elif hindi and tag=='font' and n.attrib.get('script')=='Deva' and n.attrib.get('typeface'):names.add(n.attrib['typeface'][:100])
    elif ext=='docx':
        styles=set(['Normal','DefaultParagraphFont'])
        for path,tree in trees.items():
            if path.startswith('word/') and path not in ('word/styles.xml','word/stylesWithEffects.xml','word/fontTable.xml') and not path.startswith('word/theme/'):
                collect(tree)
                for n in tree.iter():
                    if n.tag.rsplit('}',1)[-1] in ('pStyle','rStyle'):
                        styles.update(v for k,v in n.attrib.items() if k.rsplit('}',1)[-1]=='val')
        tree=trees.get('word/styles.xml')
        if tree is not None:
            definitions={next((v for k,v in n.attrib.items() if k.rsplit('}',1)[-1]=='styleId'),''):n for n in tree if n.tag.rsplit('}',1)[-1]=='style'}
            for n in tree:
                if n.tag.rsplit('}',1)[-1]=='docDefaults':collect(n)
            pending=list(styles);seen=set()
            while pending:
                name=pending.pop()
                if name in seen:continue
                seen.add(name);n=definitions.get(name)
                if n is None:continue
                collect(n)
                for child in n:
                    if child.tag.rsplit('}',1)[-1]=='basedOn':pending.extend(v for k,v in child.attrib.items() if k.rsplit('}',1)[-1]=='val')
        # Only the primary Latin/complex fallback, not all unused locale fonts.
        for path,tree in trees.items():
            if path.startswith('word/theme/'):
                for n in tree.iter():
                    if n.tag.rsplit('}',1)[-1] in ('latin','cs') and n.attrib.get('typeface'):names.add(n.attrib['typeface'][:100])
    else:
        used={0}
        for path,tree in trees.items():
            if path.startswith('xl/worksheets/'):
                collect(tree)
                for n in tree.iter():
                    v=n.attrib.get('s') if n.tag.rsplit('}',1)[-1] in ('c','row') else n.attrib.get('style') if n.tag.rsplit('}',1)[-1]=='col' else None
                    if v and v.isdigit():used.add(int(v))
        tree=trees.get('xl/styles.xml')
        if tree is not None:
            fonts=next((list(n) for n in tree if n.tag.rsplit('}',1)[-1]=='fonts'),[])
            xfs=next((list(n) for n in tree if n.tag.rsplit('}',1)[-1]=='cellXfs'),[])
            for index in used:
                if index>=len(xfs):continue
                fid=xfs[index].attrib.get('fontId','0')
                if not fid.isdigit() or int(fid)>=len(fonts):continue
                for n in fonts[int(fid)].iter():
                    if n.tag.rsplit('}',1)[-1]=='name' and n.attrib.get('val'):names.add(n.attrib['val'][:100])
    return sorted(n for n in names if n and not n.startswith('+'))[:64]

# These settings apply to the isolated conversion profile, never the user's.
def write_profile(root):
    user=root/'profile/user';user.mkdir(parents=True,mode=0o700,exist_ok=True)
    settings=[('/org.openoffice.Office.Common/Security/Scripting',{'DisableMacrosExecution':'true','MacroSecurityLevel':'3'}),
              ('/org.openoffice.Office.Writer/Content/Update',{'Link':'2','Field':'false','Chart':'false'}),
              ('/org.openoffice.Office.Calc/Content/Update',{'Link':'1'})]
    data=ET.Element('oor:items',{'xmlns:oor':'http://openoffice.org/2001/registry'})
    for path,values in settings:
        item=ET.SubElement(data,'item',{'oor:path':path})
        for name,value in values.items():ET.SubElement(ET.SubElement(item,'prop',{'oor:name':name,'oor:op':'fuse'}),'value').text=value
    (user/'registrymodifications.xcu').write_bytes(ET.tostring(data,encoding='utf-8',xml_declaration=True))

def font_overlay(root,app):
    fonts=root/'fonts'
    if not fonts.is_dir() or not any(fonts.iterdir()):return None
    base=app/'Contents';overlay=root/'brand';overlay.mkdir(mode=0o700)
    for p in base.iterdir():
        if p.name!='Resources':(overlay/p.name).symlink_to(p,target_is_directory=p.is_dir())
    resources=overlay/'Resources';resources.mkdir()
    for p in (base/'Resources').iterdir():
        if p.name=='fonts':continue
        if p.name in ('presets','registry','services','types'):shutil.copytree(p,resources/p.name)
        elif p.is_dir():(resources/p.name).symlink_to(p,target_is_directory=True)
        else:shutil.copyfile(p,resources/p.name)
    folder=resources/'fonts';folder.mkdir();ttf=folder/'truetype';ttf.mkdir()
    for p in (base/'Resources/fonts').iterdir():
        if p.name!='truetype':(folder/p.name).symlink_to(p,target_is_directory=p.is_dir())
    for p in sorted((base/'Resources/fonts/truetype').iterdir()):(ttf/p.name).symlink_to(p)
    for p in sorted(fonts.iterdir()):
        if p.is_symlink() or not p.is_file() or p.suffix.lower() not in ('.ttf','.otf','.ttc','.otc'):raise Rejected('PATH_REJECTED')
        os.link(p,ttf/('SPO-'+p.name))
    return overlay

def provider(binary):
    # Explicit app-bundle provider, never PATH, shell strings or arbitrary tools.
    app=binary.parent.parent.parent
    if binary!=app/'Contents/MacOS/soffice' or app.name!='LibreOffice.app' or not binary.is_file() or binary.is_symlink():raise Rejected('OFFICE_ENGINE_UNAVAILABLE')
    try:info=plistlib.loads((app/'Contents/Info.plist').read_bytes())
    except (OSError,ValueError):raise Rejected('OFFICE_ENGINE_UNAVAILABLE')
    if info.get('CFBundleIdentifier')!='org.libreoffice.script':raise Rejected('OFFICE_ENGINE_UNAVAILABLE')
    return app

def sandbox(root,app):
    def quoted(p):return json.dumps(str(p))
    reads=[app,root,Path('/System'),Path('/usr/lib'),Path('/usr/share'),Path('/Library/Fonts'),Path('/Library/Preferences'),Path('/Library/Application Support/Apple'),Path('/private/var/db'),Path('/dev'),Path('/etc')]
    # No home/documents or arbitrary mounted-file reads. Fonts explicitly allowed.
    userfonts=Path.home()/'Library/Fonts'
    if userfonts.is_dir():reads.append(userfonts)
    parents=set(root.parents)|set(app.parents)
    directories=' '.join('(literal '+quoted(p)+')' for p in sorted(parents,key=str))
    return '(version 1)(allow default)(deny network*)(deny file-read*)(deny file-write*)(allow file-read-metadata)(allow file-read-data '+directories+')(allow file-read* '+ ' '.join('(subpath '+quoted(p)+')' for p in reads)+')(allow file-write* (subpath '+quoted(root)+') (literal "/dev/null"))(allow network* (local unix-socket (subpath '+quoted(root)+')))'

def run_lo(root,binary,args,timeout=180,started=None):
    app=provider(binary);profile=sandbox(root,app)
    env={'PATH':'/usr/bin:/bin','LANG':'en_US.UTF-8','HOME':str(root),'TMPDIR':str(root/'tmp')+'/','SAL_DISABLE_OPENCL':'1','SAL_DISABLESKIA':'1'}
    try:
        with tempfile.TemporaryFile(dir=root) as log:
            proc=subprocess.Popen(['/usr/bin/sandbox-exec','-p',profile,str(binary)]+args,stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.DEVNULL,env=env,cwd=root)
            if started:started()
            code=proc.wait(timeout=timeout)
            log.seek(0);output=log.read(2048)
    except subprocess.TimeoutExpired:raise Rejected('OFFICE_TIMEOUT')
    except OSError:raise Rejected('OFFICE_ISOLATION_UNAVAILABLE')
    if code:raise Rejected('OFFICE_ENGINE_FAILED')
    return output

def file_uri(path):
    # pathlib.as_uri() imports urllib.request/socket in CPython 3.14. The
    # provider only needs a local URI; encode it without a network stack.
    safe=b'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/._~-'
    return 'file://'+''.join(chr(c) if c in safe else '%'+format(c,'02X') for c in os.fsencode(path))

def body_text(path):
    with zipfile.ZipFile(path) as package:
        body=ET.fromstring(package.read('word/document.xml'))
        return re.sub(r'\s+', '', ''.join(n.text or '' for n in body.iter('{http://schemas.openxmlformats.org/wordprocessingml/2006/main}t')))

def main():
    if os.getpgrp()!=os.getpid():os.setsid()
    resource.setrlimit(resource.RLIMIT_CORE,(0,0));resource.setrlimit(resource.RLIMIT_FSIZE,(104857600,104857600));resource.setrlimit(resource.RLIMIT_CPU,(170,170))
    rid=str(uuid.UUID(int=0))
    try:
        root=Path(sys.argv[1]);binary=Path(sys.argv[2]);private_root(root)
        raw=sys.stdin.buffer.readline(16385)
        if len(raw)>16384 or not raw.endswith(b'\n'):raise Rejected('FRAME_LIMIT')
        req=json.loads(raw)
        if not isinstance(req,dict) or set(req)!={'protocolVersion','requestId','command','input','options'} or type(req['protocolVersion']) is not int or req['protocolVersion']!=1 or req['input']!={} or req['options']!={}:raise Rejected('INVALID_REQUEST')
        uuid.UUID(req['requestId']);rid=req['requestId']
        if req['command'] not in COMMANDS:raise Rejected('COMMAND_UNSUPPORTED')
        for folder in ('tmp','profile','out'):(root/folder).mkdir(mode=0o700,exist_ok=True)
        if req['command']=='office_capabilities':
            version=run_lo(root,binary,['--headless','--version'],timeout=15).decode('utf8','replace').strip()
            if not re.match(r'^LibreOffice [0-9]',version):raise Rejected('OFFICE_ENGINE_FAILED')
            emit(rid,'success',dict(available=True,version=version[:140],formats=list(FORMATS),networkDenied=True));return
        if req['command']=='office_pptx_create':
            source=root/'input.fodp'
            source_info=source.lstat()
            if not stat.S_ISREG(source_info.st_mode) or source_info.st_nlink!=1 or source_info.st_size>80*1024*1024:
                raise Rejected('OFFICE_INPUT_LIMIT')
            write_profile(root)
            args=['-env:OSL_SOCKET_PATH='+str(root/'tmp'),'-env:UserInstallation='+file_uri(root/'profile'),
                  '--headless','--nologo','--nodefault','--nofirststartwizard','--norestore',
                  '--convert-to','pptx:Impress MS PowerPoint 2007 XML','--outdir',str(root/'out'),str(source)]
            run_lo(root,binary,args)
            output=root/'out/input.pptx'
            admit(output)
            expected=json.loads((root/'pptx-report.json').read_text())
            with zipfile.ZipFile(output) as deck:
                p='{http://schemas.openxmlformats.org/presentationml/2006/main}'
                a='{http://schemas.openxmlformats.org/drawingml/2006/main}'
                presentation=ET.fromstring(deck.read('ppt/presentation.xml'))
                size=presentation.find(p+'sldSz')
                slide_ids=presentation.find(p+'sldIdLst')
                if len(slide_ids)!=expected['slides'] or any(
                    abs(int(size.attrib[axis])/12700-expected[key])>.15
                    for axis,key in [('cx','width'),('cy','height')]):
                    raise Rejected('PPTX_GEOMETRY_CHANGED')
                for index, texts in enumerate(expected['expectedText'],1):
                    slide=ET.fromstring(deck.read(f'ppt/slides/slide{index}.xml'))
                    normalize=lambda value: ''.join(value.split())
                    actual=normalize(''.join(n.text or '' for n in slide.iter(a+'t')))
                    if actual!=normalize(''.join(texts)) or slide.find('.//'+p+'pic') is None:
                        raise Rejected('PPTX_CONTENT_CHANGED')
            emit(rid,'success',dict(available=True,networkDenied=True));return
        candidates=[root/('input.'+ext) for ext in FORMATS if (root/('input.'+ext)).exists()]
        if len(candidates)!=1:raise Rejected('PATH_REJECTED')
        source=candidates[0];report=admit(source);emit(rid,'progress',progress=0.2)
        if req['command']=='office_inspect':emit(rid,'success',report);return
        # Render stored views without executing macros or refreshing external data.
        write_profile(root)
        overlay=font_overlay(root,provider(binary))
        if req['command']=='office_xlsx_resave':
            if source.suffix != '.xlsx':raise Rejected('OFFICE_FORMAT_MISMATCH')
            args=['-env:OSL_SOCKET_PATH='+str(root/'tmp'),'-env:UserInstallation='+file_uri(root/'profile'),
                  '--headless','--nologo','--nodefault','--nofirststartwizard','--norestore',
                  '--convert-to','xlsx:Calc MS Excel 2007 XML','--outdir',str(root/'out'),str(source)]
            run_lo(root,binary,args,timeout=160)
            admit(root/'out/input.xlsx')
            emit(rid,'success',dict(available=True,networkDenied=True));return
        if req['command']=='office_rtf_create':
            if source.suffix != '.docx':raise Rejected('OFFICE_FORMAT_MISMATCH')
            args=['-env:OSL_SOCKET_PATH='+str(root/'tmp'),'-env:UserInstallation='+file_uri(root/'profile'),
                  '--headless','--nologo','--nodefault','--nofirststartwizard','--norestore']
            run_lo(root,binary,args+['--convert-to','rtf:Rich Text Format','--outdir',str(root/'out'),str(source)],timeout=80)
            result=root/'out/input.rtf'
            if not result.is_file() or result.is_symlink() or not 0<result.stat().st_size<=104857600:
                raise Rejected('OFFICE_NO_OUTPUT')
            with result.open('rb') as stream:
                if stream.read(6)!=b'{\\rtf1':raise Rejected('OFFICE_NO_OUTPUT')
            verified=root/'rtf-verified'
            verified.mkdir(mode=0o700)
            emit(rid,'progress',progress=0.65)
            run_lo(root,binary,args+['--convert-to','docx:Office Open XML Text','--outdir',str(verified),str(result)],timeout=80)
            reopened=verified/'input.docx'
            admit(reopened)
            if not body_text(source) or body_text(source)!=body_text(reopened):
                raise Rejected('RTF_TEXT_CHANGED')
            emit(rid,'success',dict(available=True,networkDenied=True));return
        if req['command']=='office_docx_resave':
            if source.suffix != '.docx':raise Rejected('OFFICE_FORMAT_MISMATCH')
            args=['-env:OSL_SOCKET_PATH='+str(root/'tmp'),'-env:UserInstallation='+file_uri(root/'profile'),
                  '--headless','--nologo','--nodefault','--nofirststartwizard','--norestore',
                  '--convert-to','docx:Office Open XML Text','--outdir',str(root/'out'),str(source)]
            run_lo(root,binary,args,timeout=160)
            result=root/'out/input.docx'
            admit(result)
            with zipfile.ZipFile(result) as archive:
                tree=ET.fromstring(archive.read('word/document.xml'))
                if not any(node.text and node.text.strip() for node in tree.iter('{http://schemas.openxmlformats.org/wordprocessingml/2006/main}t')):
                    raise Rejected('OFFICE_NO_OUTPUT')
            from difflib import SequenceMatcher
            before,after=body_text(source),body_text(result)
            removed=sum(b-a for tag,a,b,c,d in SequenceMatcher(None,before,after,autojunk=False).get_opcodes() if tag in ('delete','replace'))
            (root/'office-docx-quality.json').write_text(json.dumps({'changedTextCharacters':removed}))
            emit(rid,'success',dict(available=True,networkDenied=True));return
        ext=source.suffix[1:];options={'ExportBookmarks':{'type':'boolean','value':'true'},'ExportFormFields':{'type':'boolean','value':'false'},'ExportNotesPages':{'type':'boolean','value':'false'}}
        args=['-env:OSL_SOCKET_PATH='+str(root/'tmp'),'-env:UserInstallation='+ file_uri(root/'profile'),'--headless','--nologo','--nodefault','--nofirststartwizard','--norestore','--convert-to','pdf:'+FORMATS[ext][1]+':'+json.dumps(options,separators=(',',':')),'--outdir',str(root/'out'),str(source)]
        if overlay:args.insert(0,'-env:BRAND_BASE_DIR='+file_uri(overlay))
        emit(rid,'progress',progress=0.3);run_lo(root,binary,args,started=lambda:emit(rid,'progress',progress=0.4))
        result=root/'out/input.pdf'
        if not result.is_file() or result.is_symlink() or result.stat().st_size==0 or result.stat().st_size>104857600:raise Rejected('OFFICE_NO_OUTPUT')
        emit(rid,'progress',progress=0.85);emit(rid,'success',report)
    except Rejected as e:
        emit(rid,'error',error={'code':e.code,'message':e.code})
        if e.code=='OFFICE_TIMEOUT':os.killpg(os.getpgrp(),signal.SIGKILL)
    except Exception:emit(rid,'error',error={'code':'OFFICE_ENGINE_FAILED','message':'Office conversion failed; source and destination unchanged.'})
if __name__=='__main__':main()
