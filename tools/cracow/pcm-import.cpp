#include <fstream>
#include <iostream>
#include <vector>
#include <string>
#include <filesystem>
#include <cstring>
#include <algorithm>
#include <cstdint>
uint32_t u32(const char*p){uint32_t v;memcpy(&v,p,4);return v;}uint16_t u16(const char*p){uint16_t v;memcpy(&v,p,2);return v;}
void w32(std::ostream&o,uint32_t v){o.write((char*)&v,4);} void chunk(std::ostream&o,const char*t,const std::vector<char>&d){o.write(t,4);w32(o,d.size());o.write(d.data(),d.size());if(d.size()%2)o.put(0);}
int main(int argc,char**argv){try{if(argc!=3)throw std::runtime_error("Usage: pcm-import STREAM_LIST OUTPUT_DIRECTORY");std::ifstream list(argv[1]);if(!list)throw std::runtime_error("Cannot open stream list");std::string line;size_t count=0;while(std::getline(list,line)){auto tab=line.find('\t');if(tab==std::string::npos)throw std::runtime_error("Invalid stream list");size_t n=std::stoull(line.substr(0,tab));auto rel=line.substr(tab+1);auto relative=std::filesystem::path(rel);if(relative.is_absolute()||rel.empty())throw std::runtime_error("Invalid output path");for(const auto& component:relative)if(component=="..")throw std::runtime_error("Invalid output path");std::vector<char>d(n);std::cin.read(d.data(),n);if(size_t(std::cin.gcount())!=n)throw std::runtime_error("Truncated archive stream: "+rel);auto dest=std::filesystem::path(argv[2])/rel;std::filesystem::create_directories(dest.parent_path());if(dest.extension()!=".wav"){std::ofstream f(dest,std::ios::binary);f.write(d.data(),d.size());continue;}
if(n<12||memcmp(d.data(),"RIFF",4)||memcmp(d.data()+8,"WAVE",4))throw std::runtime_error("Not WAV");std::vector<char>fmt,pcm,smpl;uint32_t rate=0;uint16_t channels=0,bits=0;
for(size_t p=12;p+8<=n;){uint32_t len=u32(d.data()+p+4);if(p+8+len>n)throw std::runtime_error("Bad chunk");const char*v=d.data()+p+8;
if(!memcmp(d.data()+p,"fmt ",4)){if(len<16||u16(v)!=1)throw std::runtime_error("Expected PCM");channels=u16(v+2);rate=u32(v+4);bits=u16(v+14);fmt.assign(v,v+16);uint16_t block=channels*2,b=16;uint32_t bytes=rate*block;memcpy(fmt.data()+8,&bytes,4);memcpy(fmt.data()+12,&block,2);memcpy(fmt.data()+14,&b,2);}
if(!memcmp(d.data()+p,"smpl",4))smpl.assign(v,v+len);
if(!memcmp(d.data()+p,"data",4)){if(bits!=24&&bits!=16)throw std::runtime_error("Expected 16/24-bit");if(bits==16)pcm.assign(v,v+len);else{pcm.resize(len/3*2);for(size_t i=0,j=0;i+2<len;i+=3,j+=2){pcm[j]=v[i+1];pcm[j+1]=v[i+2];}}}p+=8+len+(len&1);}
if(fmt.empty()||pcm.empty()||channels!=2)throw std::runtime_error("Invalid stereo sample");
// Blend the end of a sustain loop into audio immediately before its start.
// This keeps the loop period and sample pitch unchanged.
if(smpl.size()>=60&&u32(smpl.data()+28)){uint32_t infinite=0;memcpy(smpl.data()+56,&infinite,4);uint32_t start=u32(smpl.data()+44),end=u32(smpl.data()+48)+1;uint32_t fade=std::min({rate/200,start,(end-start)/2});if(start>=end||size_t(end)*4>pcm.size())throw std::runtime_error("Invalid loop");for(uint32_t i=0;i<fade;i++)for(int c=0;c<2;c++){int16_t a,b;size_t dst=((end-fade+i)*2+c)*2,src=((start-fade+i)*2+c)*2;memcpy(&a,pcm.data()+dst,2);memcpy(&b,pcm.data()+src,2);float t=float(i+1)/fade;int16_t mix=int16_t(a*(1-t)+b*t);memcpy(pcm.data()+dst,&mix,2);}}
std::ofstream out(dest,std::ios::binary);out.write("RIFF",4);w32(out,4+8+fmt.size()+8+pcm.size()+(smpl.empty()?0:8+smpl.size()+(smpl.size()%2)));out.write("WAVE",4);chunk(out,"fmt ",fmt);if(!smpl.empty())chunk(out,"smpl",smpl);chunk(out,"data",pcm);if(!out)throw std::runtime_error("Write failed");count++;if(count%200==0)std::cerr<<count<<" WAV files converted\n";
}return 0;}catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
