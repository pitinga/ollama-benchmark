using System;
using System.IO;
using System.Text;
using System.Collections.Generic;
using System.Security.Cryptography;
using System.Text.RegularExpressions;

namespace AdaptiveBenchmark {
    // Read metadata only, not tensors. Little-endian GGUF v2/v3.
    // Every read and skip is bounded by the supplied prefix.
    public static class GgufPrefix {
        static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
        static readonly Regex GeometryKey = new Regex(
            @"^[a-z0-9_]+\.(context_length|block_count|embedding_length|attention\.(head_count|head_count_kv|key_length|value_length|recurrent_layers)|ssm\.(inner_size|state_size|conv_kernel|group_count|time_step_rank)|full_attention_interval|feed_forward_length|target_layers|target_hidden_size|nextn_predict_layers|expert_count|expert_used_count)$",
            RegexOptions.CultureInvariant);
        static void Skip(BinaryReader r, ulong n) {
            if (n > (ulong)(r.BaseStream.Length-r.BaseStream.Position)) throw new EndOfStreamException();
            r.BaseStream.Position += (long)n;
        }
        static string Str(BinaryReader r, bool keep, int limit) {
            ulong n = r.ReadUInt64();
            if (n > (ulong)(r.BaseStream.Length-r.BaseStream.Position)) throw new EndOfStreamException();
            if (!keep) { Skip(r,n); return null; }
            if (n > (ulong)limit) throw new InvalidDataException("GGUF string limit");
            return Utf8.GetString(r.ReadBytes((int)n));
        }
        static int Width(uint t) {
            switch(t) { case 0: case 1: case 7: return 1; case 2: case 3: return 2;
            case 4: case 5: case 6: return 4; case 10: case 11: case 12: return 8; default: return 0; }
        }
        static object Scalar(BinaryReader r,uint t,bool keep) {
            if(t==8) return Str(r,keep,65536);
            int width=Width(t);
            if(width==0) throw new InvalidDataException("GGUF scalar type");
            if(!keep) { Skip(r,(ulong)width); return null; }
            switch(t) {
                case 0:return r.ReadByte(); case 1:return r.ReadSByte(); case 2:return r.ReadUInt16();
                case 3:return r.ReadInt16(); case 4:return r.ReadUInt32(); case 5:return r.ReadInt32();
                case 6:return r.ReadSingle(); case 7:byte b=r.ReadByte();if(b>1)throw new InvalidDataException("GGUF boolean");return b==1;
                case 10:return r.ReadUInt64(); case 11:return r.ReadInt64(); case 12:return r.ReadDouble();
                default:throw new InvalidDataException("GGUF scalar type");
            }
        }

        // Comparison is optional. A prefix may cover all metadata but not
        // every tensor descriptor; such a model is still independently
        // eligible for geometry review, never for quantization equivalence.
        public static Dictionary<string,object> Compare(byte[] prefix) {
            Parse(prefix); // validate every metadata value/length first
            using(var r=new BinaryReader(new MemoryStream(prefix,false),Utf8)) {
                r.ReadUInt32(); uint version=r.ReadUInt32();
                ulong tensors=r.ReadUInt64(), count=r.ReadUInt64();
                var entries=new SortedDictionary<string,string>(StringComparer.Ordinal);
                var shapes=new SortedDictionary<string,string>(StringComparer.Ordinal);
                string source=null;
                for(ulong i=0;i<count;i++){
                    string key=Str(r,true,256);
                    int start=(int)r.BaseStream.Position;
                    uint t=r.ReadUInt32();
                    if(t==9){
                        uint et=r.ReadUInt32();ulong n=r.ReadUInt64();
                        if(et==8){for(ulong j=0;j<n;j++)Scalar(r,et,false);}
                        else Skip(r,n*(ulong)Width(et));
                    }else if((key=="general.source.repo_url" || key=="general.source.url") && t==8){
                        string value=(string)Scalar(r,t,true);
                        // Only an explicit immutable source revision, not a
                        // repository homepage, name, base-model or tag.
                        if(Regex.IsMatch(value,@"^https://(?:huggingface\.co|github\.com)/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/tree/[a-f0-9]{40}$")){
                            if(source!=null && source!=value)throw new InvalidDataException("GGUF conflicting source revision");
                            source=value;
                        }
                    }else Scalar(r,t,false);
                    if(key!="general.file_type" && key!="general.quantization_version"){
                        int length=(int)r.BaseStream.Position-start;
                        entries.Add(key,Convert.ToHexString(SHA256.HashData(new ReadOnlySpan<byte>(prefix,start,length))).ToLowerInvariant());
                    }
                }
                if(source==null || tensors>65536)return null;
                for(ulong i=0;i<tensors;i++){
                    string name=Str(r,true,64);
                    if(name.Length==0)throw new InvalidDataException("GGUF empty tensor name");
                    uint rank=r.ReadUInt32();if(rank==0 || rank>4)throw new InvalidDataException("GGUF tensor rank");
                    var dims=new List<string>();
                    for(uint j=0;j<rank;j++){ulong n=r.ReadUInt64();if(n==0 || n>Int64.MaxValue)throw new InvalidDataException("GGUF tensor dimension");dims.Add(n.ToString(System.Globalization.CultureInfo.InvariantCulture));}
                    r.ReadUInt32();r.ReadUInt64(); // quantized type and byte offset deliberately excluded
                    shapes.Add(name,String.Join(",",dims));
                }
                string Fingerprint(SortedDictionary<string,string> items){
                    using(var memory=new MemoryStream())
                    using(var writer=new BinaryWriter(memory,Utf8,true)){
                        foreach(var pair in items){writer.Write(pair.Key);writer.Write(pair.Value);}
                        writer.Flush();
                        return Convert.ToHexString(SHA256.HashData(memory.ToArray())).ToLowerInvariant();
                    }
                }
                return new Dictionary<string,object>(StringComparer.Ordinal){
                    {"SourceRevision",source},{"GgufVersion",version},{"TensorCount",tensors},
                    {"MetadataSha256",Fingerprint(entries)},{"TensorShapeSha256",Fingerprint(shapes)}
                };
            }
        }

        public static Dictionary<string,object> Parse(byte[] prefix) {
            if(prefix==null || prefix.Length>32*1024*1024 || prefix.Length<24) throw new InvalidDataException("GGUF prefix size");
            using(var r=new BinaryReader(new MemoryStream(prefix,false),Utf8)) {
                if(r.ReadUInt32()!=0x46554747) throw new InvalidDataException("GGUF little endian magic");
                uint version=r.ReadUInt32();if(version!=2 && version!=3)throw new InvalidDataException("GGUF version");
                ulong tensors=r.ReadUInt64(), count=r.ReadUInt64();
                if(tensors==0 || tensors>1000000 || count==0 || count>65536)throw new InvalidDataException("GGUF counts");
                var result=new Dictionary<string,object>(StringComparer.Ordinal);
                var seen=new HashSet<string>(StringComparer.Ordinal);
                var tokenizer=new SortedDictionary<string,string>(StringComparer.Ordinal);
                ulong strings=0;
                for(ulong i=0;i<count;i++){
                    string key=Str(r,true,256);
                    if(!Regex.IsMatch(key,@"^[a-zA-Z0-9_.-]+$") || !seen.Add(key))throw new InvalidDataException("GGUF metadata key");
                    bool keep=key=="general.architecture" || key=="general.file_type" || GeometryKey.IsMatch(key);
                    int start=(int)r.BaseStream.Position;
                    uint t=r.ReadUInt32();
                    if(t!=9){
                        object value=Scalar(r,t,keep);if(keep)result.Add(key,value);
                    }else{
                        uint et=r.ReadUInt32();ulong n=r.ReadUInt64();
                        if(n>2000000 || (keep && n>1024) || (et!=8 && Width(et)==0))throw new InvalidDataException("GGUF array limit/type");
                        if(!keep && et!=8){Skip(r,n*(ulong)Width(et));}
                        else{
                            if(et==8){strings+=n;if(strings>2000000)throw new InvalidDataException("GGUF total string count");}
                            object[] values=keep?new object[(int)n]:null;
                            for(ulong j=0;j<n;j++){object value=Scalar(r,et,keep);if(keep)values[(int)j]=value;}
                            if(keep)result.Add(key,values);
                        }
                    }
                    if(key.StartsWith("tokenizer.ggml.",StringComparison.Ordinal)){
                        int length=(int)r.BaseStream.Position-start;
                        tokenizer.Add(key,Convert.ToHexString(SHA256.HashData(new ReadOnlySpan<byte>(prefix,start,length))).ToLowerInvariant());
                    }
                }
                // No tokenizer equivalence from a model name or a few special tokens.
                if(tokenizer.ContainsKey("tokenizer.ggml.model") && tokenizer.ContainsKey("tokenizer.ggml.tokens")){
                    using(var memory=new MemoryStream())
                    using(var writer=new BinaryWriter(memory,Utf8,true)){
                        foreach(var pair in tokenizer){writer.Write(pair.Key);writer.Write(pair.Value);}
                        writer.Flush();
                        result.Add("_tokenizer_sha256",Convert.ToHexString(SHA256.HashData(memory.ToArray())).ToLowerInvariant());
                    }
                }
                result.Add("_metadata_bytes",r.BaseStream.Position);
                return result;
            }
        }
    }
}
