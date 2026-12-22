import Foundation

extension RemoteControlServer {
    /// Context checkpoints inside a reply as collapsed "Checkpoint, part N" rows: the browser's
    /// copy of `ReplyCheckpoints`, run against `Specs/turn-events/reply-checkpoints.v1.json`.
    static let webAppReplyCheckpointScript = #"""
    const replyCheckpointFence="cantrip-checkpoint";
    function replyCheckpointPending(line){return Boolean(line)&&("```"+replyCheckpointFence).startsWith(line)}
    function replyCheckpointPieces(text,streaming=false,after=0){
      const source=String(text||"");
      if(!source.includes(replyCheckpointFence)&&!(streaming&&replyCheckpointPending(source.slice(source.lastIndexOf("\n")+1).trim())))return [{text:source}];
      const pieces=[],lines=source.split("\n");let prose=[],body=null,quote=null,part=after;
      const opens=line=>line.startsWith("```")&&line.slice(3).trim()===replyCheckpointFence;
      const flush=()=>{const joined=prose.join("\n").replace(/^[\r\n]+|[\r\n]+$/g,"");if(joined.trim())pieces.push({text:joined});prose=[]};
      const finish=complete=>{part++;pieces.push({part,checkpoint:body.join("\n").trim(),complete})};
      lines.forEach((line,index)=>{const trimmed=line.trim();
        if(body){if(trimmed==="```"){finish(true);body=null}else if(opens(trimmed)){finish(false);body=[]}else body.push(line);return}
        if(quote){if(trimmed.length>=quote.count&&[...trimmed].every(c=>c===quote.mark))quote=null;prose.push(line);return}
        if(opens(trimmed)){flush();body=[];return}
        if(streaming&&index===lines.length-1&&replyCheckpointPending(trimmed))return;
        const mark=trimmed[0];if(mark==="`"||mark==="~"){let count=0;while(trimmed[count]===mark)count++;if(count>=(mark==="`"?4:3))quote={mark,count}}
        prose.push(line)});
      if(body)finish(false);
      flush();return pieces}
    function countReplyCheckpoints(text){return replyCheckpointPieces(text).filter(piece=>piece.part).length}
    // The newest note (from `start`) as one plain line; a checkpoint is named, never quoted.
    function latestWebNote(notes,start){const note=notes.slice(start),last=replyCheckpointPieces(note,true,countReplyCheckpoints(notes.slice(0,start))).at(-1);
      return last?.part?`Checkpoint, part ${last.part}`:note.replace(/\*\*|__|`/g,"").trim()}
    function replyCheckpointRow(messageID,piece,writing){
      const details=remember(document.createElement("details"),`checkpoint:${messageID}:${piece.part}`),summary=document.createElement("summary"),label=document.createElement("span"),body=document.createElement("div");
      details.className="disclosure reply-checkpoint";body.className="disclosure-body";body.style.whiteSpace="pre-wrap";body.style.overflowWrap="anywhere";body.style.color="var(--text)";body.style.fontSize="13px";
      label.textContent=`Checkpoint, part ${piece.part}`;summary.append(statusIcon(writing?"running":"succeeded"),label);body.textContent=piece.checkpoint;
      details.append(summary,body);return details}
    // Reply text with each checkpoint as a row where it was written. `after`: checkpoints earlier in the reply.
    function appendReplyProse(parent,text,messageID,streaming=false,after=0){
      for(const piece of replyCheckpointPieces(text,streaming,after)){
        if(piece.part)parent.append(replyCheckpointRow(messageID,piece,streaming&&!piece.complete));else if(piece.text)appendProse(parent,piece.text)}}
    """#
}
